defmodule Iexcat.Audio.Wav do
  @moduledoc "Mono PCM16 little-endian WAV encode/decode and linear resampling."

  @doc "Wraps mono PCM16LE samples in a WAV container."
  @spec encode(binary, pos_integer) :: binary
  def encode(pcm, rate) when is_binary(pcm) and is_integer(rate) and rate > 0 do
    size = byte_size(pcm)

    <<"RIFF", size + 36::32-little, "WAVE", "fmt ", 16::32-little, 1::16-little, 1::16-little,
      rate::32-little, rate * 2::32-little, 2::16-little, 16::16-little, "data", size::32-little,
      pcm::binary>>
  end

  @doc """
  Reads a PCM16 WAV by walking its chunks (no fixed 44-byte header assumed).
  A data size of 0 or 0xFFFFFFFF (streamed WAV) means "to the end of the file".
  """
  @spec decode(binary) :: {:ok, %{pcm: binary, rate: integer, channels: integer}} | :error
  def decode(<<"RIFF", _::32-little, "WAVE", chunks::binary>>), do: walk(chunks, nil)
  def decode(_), do: :error

  defp walk(<<"fmt ", size::32-little, rest::binary>>, _fmt) when byte_size(rest) >= size do
    <<body::binary-size(size), rest::binary>> = rest

    case body do
      <<_format::16-little, channels::16-little, rate::32-little, _::32, _::16, 16::16-little,
        _::binary>> ->
        walk(skip_pad(rest, size), %{rate: rate, channels: channels})

      _ ->
        :error
    end
  end

  defp walk(<<"data", size::32-little, rest::binary>>, %{} = fmt) do
    pcm =
      if size in [0, 0xFFFFFFFF] or size > byte_size(rest),
        do: rest,
        else: binary_part(rest, 0, size)

    pcm = binary_part(pcm, 0, byte_size(pcm) - rem(byte_size(pcm), 2))
    {:ok, Map.put(fmt, :pcm, pcm)}
  end

  defp walk(<<_id::binary-size(4), size::32-little, rest::binary>>, fmt)
       when byte_size(rest) >= size do
    walk(skip_pad(binary_part(rest, size, byte_size(rest) - size), size), fmt)
  end

  defp walk(_, _), do: :error

  # Chunks are word-aligned: an odd-sized chunk is followed by one pad byte.
  defp skip_pad(<<_, rest::binary>>, size) when rem(size, 2) == 1, do: rest
  defp skip_pad(rest, _size), do: rest

  @doc "Resamples mono PCM16LE from `from` Hz to `to` Hz by linear interpolation."
  @spec resample(binary, pos_integer, pos_integer) :: binary
  def resample(pcm, rate, rate), do: pcm

  def resample(pcm, from, to) do
    samples = for <<s::16-signed-little <- pcm>>, do: s
    count = length(samples)

    if count < 2 do
      pcm
    else
      tuple = List.to_tuple(samples)
      out_count = div(count * to, from)

      for i <- 0..(out_count - 1)//1, into: <<>> do
        pos = i * from / to
        idx = min(trunc(pos), count - 1)
        next = min(idx + 1, count - 1)
        frac = pos - idx
        a = elem(tuple, idx)
        b = elem(tuple, next)
        <<round(a + (b - a) * frac)::16-signed-little>>
      end
    end
  end
end
