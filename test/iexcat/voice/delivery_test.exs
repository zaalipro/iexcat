defmodule Iexcat.Voice.DeliveryTest do
  use ExUnit.Case, async: true

  alias Iexcat.Searches.Search
  alias Iexcat.Voice.Delivery

  # The answer being read out, as it was queued, and the latest row the
  # session passes to finish/3 (here after a counted Brain error).
  @stored %Search{id: 1, query: "best-selling car", status: "ready"}
  @latest %{@stored | brain_errors: 1}

  # The current answer's states as {audio, acked}: nothing sent, audio sent,
  # an acknowledgement alone, and audio sent and acknowledged.
  @none {false, false}
  @audio {true, false}
  @ack {false, true}
  @heard {true, true}
  @any [@none, @audio, @ack, @heard]

  # finish/3's table, one test per row: the outcomes, the condition, the
  # states that meet it, the result and whether the queue ends up paused.
  @outcomes [
    {[:completed], "in any state", @any, :delivered, false},
    {[:empty], "in any state", @any, :unheard, true},
    {[:stopped], "with audio", [@audio, @heard], :delivered, true},
    {[:stopped], "with no audio", [@none, @ack], :unheard, true},
    {[:failed, :lost, :ack_timeout], "with audio and acked", [@heard], :delivered, true},
    {[:failed, :lost, :ack_timeout], "otherwise", [@none, @audio, @ack], :unheard, true},
    {[:cancelled], "in any state", @any, :cancelled, true}
  ]

  for {outcomes, condition, states, result, pauses} <- @outcomes do
    test "finish/3: #{Enum.map_join(outcomes, ", ", &inspect/1)} #{condition} gives " <>
           "#{inspect(result)}#{if pauses, do: " and pauses"}" do
      for outcome <- unquote(outcomes), {audio, acked} <- unquote(Macro.escape(states)) do
        answering = answering(audio, acked)

        expected = %{
          answering
          | queue: queue_after(unquote(result)),
            current: nil,
            paused: unquote(pauses)
        }

        # The case is on both sides, so a failure names it.
        assert {outcome, audio, acked, Delivery.finish(answering, outcome, @latest)} ==
                 {outcome, audio, acked, {unquote(result), @latest, expected}}
      end
    end
  end

  test "finish/3 never lifts a pause" do
    paused = answering(true, true) |> Delivery.pause()

    assert {:delivered, @latest, %Delivery{paused: true}} =
             Delivery.finish(paused, :completed, @latest)
  end

  test "finish/3 never queues a search twice" do
    # A copy of the answer's search is queued as well.
    copy = answering(false, false) |> Delivery.push(@stored)

    assert {:unheard, @latest, d} = Delivery.finish(copy, :empty, @latest)
    assert d.queue == [@latest, search(2)]
  end

  test "skip/1 clears the current answer, with no pause and nothing put back" do
    assert Delivery.skip(answering(true, true)) ==
             %Delivery{queue: [search(2)], paused: false, voice: false, current: nil}

    paused = Delivery.pause(answering(false, false))
    assert %Delivery{paused: true, current: nil} = Delivery.skip(paused)
  end

  test "new/1 queues the searches in order, with nothing paused or current" do
    assert Delivery.new([search(1), search(2)]) ==
             %Delivery{queue: [search(1), search(2)], paused: false, voice: false, current: nil}
  end

  test "the queue keeps its order through push, push_front, move_front, drop and take" do
    d = Delivery.new([search(1), search(2)])

    d = d |> Delivery.push(search(3)) |> Delivery.push_front(search(4))
    assert ids(d) == [4, 1, 2, 3]

    d = Delivery.move_front(d, 2)
    assert ids(d) == [2, 4, 1, 3]

    d = Delivery.drop(d, 4)
    assert ids(d) == [2, 1, 3]

    assert {%Search{id: 1}, d} = Delivery.take(d, 1)
    assert ids(d) == [2, 3]
    assert d.current == %{search: search(1), audio: false, acked: false}
  end

  test "next/1 moves the head into current" do
    assert {%Search{id: 1}, d} = Delivery.next(Delivery.new([search(1), search(2)]))
    assert ids(d) == [2]
    assert d.current == %{search: search(1), audio: false, acked: false}

    assert Delivery.next(Delivery.new([])) == :empty
  end

  # Reading a result as text takes it while the spoken queue is paused.
  test "take/2 works on a paused queue, which stays paused" do
    paused = Delivery.pause(Delivery.new([search(1), search(2)]))

    assert {%Search{id: 2}, d} = Delivery.take(paused, 2)
    assert d.paused
    assert d.current == %{search: search(2), audio: false, acked: false}
    assert ids(d) == [1]
  end

  test "ids that aren't queued change nothing" do
    d = Delivery.new([search(1), search(2)])

    assert Delivery.move_front(d, 3) == d
    assert Delivery.drop(d, 3) == d
    assert Delivery.take(d, 3) == :error
  end

  test "heard?/1 is true once the current answer's audio was sent and acknowledged" do
    assert Delivery.heard?(answering(true, true))

    for {audio, acked} <- [@none, @audio, @ack],
        do: refute(Delivery.heard?(answering(audio, acked)))

    refute Delivery.heard?(Delivery.new([search(1)]))
  end

  test "audio_sent/1 and acked/1 mark the current answer, and do nothing without one" do
    {_search, d} = Delivery.next(Delivery.new([search(1)]))

    assert Delivery.audio_sent(d).current == %{search: search(1), audio: true, acked: false}

    assert (d |> Delivery.audio_sent() |> Delivery.acked()).current ==
             %{search: search(1), audio: true, acked: true}

    idle = Delivery.new([search(1)])
    assert Delivery.audio_sent(idle) == idle
    assert Delivery.acked(idle) == idle
  end

  test "pause/1, resume/1 and voice/2 set the flags" do
    d = Delivery.new([])

    assert Delivery.pause(d).paused
    refute Delivery.resume(Delivery.pause(d)).paused
    assert Delivery.voice(d, true).voice
    refute Delivery.voice(Delivery.voice(d, true), false).voice
  end

  test "waiting?/1 is false when paused, when an answer is current and when the queue is empty" do
    d = Delivery.new([search(1), search(2)])
    assert Delivery.waiting?(d)

    refute Delivery.waiting?(Delivery.pause(d))
    assert Delivery.waiting?(d |> Delivery.pause() |> Delivery.resume())

    {_search, answering} = Delivery.next(d)
    refute Delivery.waiting?(answering)

    refute Delivery.waiting?(Delivery.new([]))
  end

  test "waiting?/1 leaves out the voice flag" do
    d = Delivery.new([search(1)])

    refute d.voice
    assert Delivery.waiting?(d)
    assert Delivery.waiting?(Delivery.voice(d, true))
  end

  test "find/2 ignores case and spacing" do
    car = search(1, "Best-selling car")
    weather = search(2, "the weather tomorrow")
    d = Delivery.new([car, weather])

    assert Delivery.find(d, "  best-SELLING   car ") == car
    assert Delivery.find(d, "The\nweather\ttomorrow") == weather
    assert Delivery.find(d, "best-selling cars") == nil
  end

  test "ack_timeout_ms/2 is the first sentence's audio length plus the default margin" do
    # 48,000 bytes of 16-bit mono PCM at 24,000 Hz last one second.
    assert Delivery.ack_timeout_ms(48_000, 24_000) == 6_000
    assert Delivery.ack_timeout_ms(36_000, 24_000) == 5_750
  end

  test "timing/0 has the test environment's short gap and the default deadline and margin" do
    assert Delivery.timing().gap_ms == 100
    assert Delivery.timing() == %{gap_ms: 100, deadline_ms: 60_000, ack_margin_ms: 5_000}
  end

  defp search(id, query \\ "q"), do: %Search{id: id, query: query, status: "ready"}

  defp ids(%Delivery{queue: queue}), do: Enum.map(queue, & &1.id)

  # A delivery reading out @stored, with search 2 still queued.
  defp answering(audio, acked) do
    {_search, d} = Delivery.next(Delivery.new([@stored, search(2)]))
    d = if audio, do: Delivery.audio_sent(d), else: d
    if acked, do: Delivery.acked(d), else: d
  end

  defp queue_after(:unheard), do: [@latest, search(2)]
  defp queue_after(_result), do: [search(2)]
end
