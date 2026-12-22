defmodule Iexcat.SettingsTest do
  use Iexcat.DataCase

  alias Iexcat.{Keys, Secrets, Settings}

  defp masked(name), do: Enum.map(Settings.key_list(name), & &1.masked)

  test "defaults are returned when nothing is stored" do
    assert Settings.get()["memory"]["compact_at"] == 500_000
    assert Settings.get()["search"] == %{"enabled" => true, "tavily_url" => nil}
  end

  test "tavily tokens and brave keys are stored like the other keys" do
    :ok = Settings.put_secret("tavily", "th-main-0001")
    :ok = Settings.add_key("tavily", "th-backup-0002")
    :ok = Settings.put_secret("brave", "BSAmainKey0003")

    assert Settings.keys("tavily") == ["th-main-0001", "th-backup-0002"]
    assert Settings.keys("brave") == ["BSAmainKey0003"]
    assert masked("brave") == ["••••0003"]

    %{rows: [[raw]]} = Repo.query!("SELECT secrets FROM settings WHERE id = 1")
    refute raw =~ "th-main" or raw =~ "BSAmain"
  end

  test "secrets are stored encrypted" do
    assert :ok = Settings.put_secret("groq", "gsk_abc123456789")
    assert hd(Settings.keys("groq")) == "gsk_abc123456789"

    %{rows: [[raw]]} = Repo.query!("SELECT secrets FROM settings WHERE id = 1")
    refute raw =~ "gsk_abc"

    assert masked("groq") == ["gsk_••••6789"]

    # A `_` inside a key body must not reveal the start of the key.
    assert :ok = Settings.put_secret("brain", "sk-proj-Ab3dE_f9GhwXyz")
    assert masked("brain") == ["••••wXyz"]
  end

  test "short secrets never appear in full in a masked hint" do
    :ok = Settings.put_secret("brain", "abcd")
    assert masked("brain") == ["••••"]
  end

  test "keys keep their order, refuse duplicates and stop at six" do
    assert Settings.keys("groq") == []
    assert masked("groq") == []

    assert :ok = Settings.add_key("groq", "gsk_main_key_0000")
    assert hd(Settings.keys("groq")) == "gsk_main_key_0000"
    assert :ok = Settings.add_key("groq", "gsk_backup_one_1111")
    assert :ok = Settings.add_key("groq", "  gsk_backup_two_2222 ")

    assert Settings.keys("groq") == [
             "gsk_main_key_0000",
             "gsk_backup_one_1111",
             "gsk_backup_two_2222"
           ]

    assert masked("groq") == ["gsk_••••0000", "gsk_••••1111", "gsk_••••2222"]

    assert {:error, :duplicate} = Settings.add_key("groq", "gsk_main_key_0000")
    assert {:error, :duplicate} = Settings.add_key("groq", "gsk_backup_two_2222")

    for n <- 3..5,
        do: assert(:ok = Settings.add_key("groq", "gsk_backup_#{n}_#{n}#{n}#{n}#{n}"))

    assert {:error, :too_many} = Settings.add_key("groq", "gsk_backup_6_6666")
    assert length(masked("groq")) == 6

    first_backup = Settings.key_id("gsk_backup_one_1111")
    assert :ok = Settings.delete_key("groq", first_backup)

    assert Enum.take(Settings.keys("groq"), 3) == [
             "gsk_main_key_0000",
             "gsk_backup_two_2222",
             "gsk_backup_3_3333"
           ]

    assert :ok = Settings.delete_key("groq", first_backup)
    assert length(Settings.keys("groq")) == 5

    # Each provider has its own list.
    assert Settings.keys("elevenlabs") == []
    assert :ok = Settings.add_key("brain", "sk-proj-Ab3dE_f9GhwXyz")
    assert masked("brain") == ["••••wXyz"]

    %{rows: [[raw]]} = Repo.query!("SELECT secrets FROM settings WHERE id = 1")
    refute raw =~ "gsk_backup"
    refute raw =~ "Ab3dE"
  end

  describe "the key list" do
    setup do
      :ok = Settings.put_secret("groq", "gsk_key_a_000000aaaa")
      :ok = Settings.add_key("groq", "gsk_key_b_000000bbbb")
      :ok = Settings.add_key("groq", "gsk_key_c_000000cccc")
      Phoenix.PubSub.subscribe(Iexcat.PubSub, "settings")
      %{list: Settings.key_list("groq")}
    end

    test "is masked, with ids that reveal no key", %{list: list} do
      assert Enum.map(list, & &1.masked) == ["gsk_••••aaaa", "gsk_••••bbbb", "gsk_••••cccc"]

      ids = Enum.map(list, & &1.id)
      assert length(Enum.uniq(ids)) == 3

      for id <- ids do
        assert id =~ ~r/\A[0-9a-f]{16}\z/
        refute id =~ "aaaa" or id =~ "gsk"
      end

      # Keyed by the encryption key, not a plain hash that a short key could
      # be guessed back from. Not async, so changing the key is safe here.
      key = "gsk_key_a_000000aaaa"
      assert Settings.key_id(key) == hd(ids)
      plain = :sha256 |> :crypto.hash(key) |> binary_part(0, 8) |> Base.encode16(case: :lower)
      refute hd(ids) == plain

      original = Application.fetch_env!(:iexcat, :encryption_key)
      on_exit(fn -> Application.put_env(:iexcat, :encryption_key, original) end)
      Application.put_env(:iexcat, :encryption_key, :crypto.strong_rand_bytes(32))
      refute Settings.key_id(key) == hd(ids)
      Application.put_env(:iexcat, :encryption_key, original)
    end

    test "reorders by id, and the new first key is the main key", %{list: list} do
      [a, b, c] = Enum.map(list, & &1.id)
      assert :ok = Settings.reorder_keys("groq", [b, c, a])
      assert_received {:secrets_changed, "groq", _}

      assert Settings.keys("groq") == [
               "gsk_key_b_000000bbbb",
               "gsk_key_c_000000cccc",
               "gsk_key_a_000000aaaa"
             ]

      assert hd(Settings.keys("groq")) == "gsk_key_b_000000bbbb"
      assert Enum.map(Settings.key_list("groq"), & &1.id) == [b, c, a]
    end

    # The list can change on another device before the new order arrives.
    test "a reorder never loses, doubles or adds a key", %{list: list} do
      [a, b, c] = Enum.map(list, & &1.id)

      for {order, result} <- [
            {[c, "gone", a], [c, a, b]},
            {[b, b, 1], [b, c, a]},
            {[], [b, c, a]}
          ] do
        assert :ok = Settings.reorder_keys("groq", order)
        assert Enum.map(Settings.key_list("groq"), & &1.id) == result
      end
    end

    test "removing the first key promotes the next; removing the last clears it", %{list: list} do
      [a, b, c] = Enum.map(list, & &1.id)

      assert :ok = Settings.delete_key("groq", a)
      assert_received {:secrets_changed, "groq", _}
      assert hd(Settings.keys("groq")) == "gsk_key_b_000000bbbb"
      assert Settings.keys("groq") == ["gsk_key_b_000000bbbb", "gsk_key_c_000000cccc"]

      # Ids name keys, not places: one seen before a removal still works.
      assert :ok = Settings.delete_key("groq", c)
      assert Settings.keys("groq") == ["gsk_key_b_000000bbbb"]

      assert :ok = Settings.delete_key("groq", b)
      assert Settings.keys("groq") == []
      assert Settings.keys("groq") == []
      assert Settings.key_list("groq") == []
    end

    test "removing a key that is already gone writes nothing", %{list: list} do
      [a | _] = Enum.map(list, & &1.id)
      assert :ok = Settings.delete_key("groq", a)
      assert_received {:secrets_changed, "groq", _}
      # Encryption takes a fresh IV each time, so any write would show here.
      stored = Settings.row().secrets

      assert :ok = Settings.delete_key("groq", a)
      assert :ok = Settings.delete_key("groq", "0000000000000000")
      refute_received {:secrets_changed, _, _}
      assert Settings.row().secrets == stored
    end

    test "a reorder forgets which key last worked", %{list: list} do
      :ets.delete(Keys, "groq")
      assert :ok = Keys.with_rotation("groq", Settings.keys("groq"), fn _key -> :ok end)
      assert Keys.in_use("groq", Settings.keys("groq")) == 0

      :ok = Settings.reorder_keys("groq", list |> Enum.map(& &1.id) |> Enum.reverse())
      assert Keys.in_use("groq", Settings.keys("groq")) == nil
    end
  end

  test "keys saved by earlier versions are read and added to" do
    secrets = %{
      "groq" => Secrets.encrypt("gsk_main_key_0000"),
      "groq_backups" => [Secrets.encrypt("gsk_backup_one_1111")]
    }

    Settings.update!(Settings.row(), secrets: secrets)
    assert Settings.keys("groq") == ["gsk_main_key_0000", "gsk_backup_one_1111"]

    :ok = Settings.add_key("groq", "gsk_backup_two_2222")
    assert %{"groq" => _, "groq_backups" => [_, _]} = Settings.row().secrets
  end

  describe "add_key/3 with first: true" do
    setup do
      :ok = Settings.add_key("tavily", "th-a")
      :ok = Settings.add_key("tavily", "th-b")
      Phoenix.PubSub.subscribe(Iexcat.PubSub, "settings")
    end

    test "puts the key first, or moves it up if it was saved" do
      assert :ok = Settings.add_key("tavily", "  th-new\n", first: true)
      assert_received {:secrets_changed, "tavily", _}
      assert Settings.keys("tavily") == ["th-new", "th-a", "th-b"]

      assert :ok = Settings.add_key("tavily", "th-b", first: true)
      assert Settings.keys("tavily") == ["th-b", "th-new", "th-a"]
    end

    test "refuses a seventh key and writes nothing" do
      for n <- 3..6 do
        :ok = Settings.add_key("tavily", "th-#{n}")
        assert_received {:secrets_changed, "tavily", _}
      end

      assert {:error, :too_many} = Settings.add_key("tavily", "th-7", first: true)
      refute_received {:secrets_changed, _, _}
      assert Settings.keys("tavily") == ["th-a", "th-b", "th-3", "th-4", "th-5", "th-6"]

      # One of the six moves up all the same.
      assert :ok = Settings.add_key("tavily", "th-6", first: true)
      assert Settings.keys("tavily") == ["th-6", "th-a", "th-b", "th-3", "th-4", "th-5"]
    end

    test "forgets which key last worked" do
      :ets.delete(Keys, "tavily")
      assert :ok = Keys.with_rotation("tavily", Settings.keys("tavily"), fn _key -> :ok end)
      assert Keys.in_use("tavily", Settings.keys("tavily")) == 0

      :ok = Settings.add_key("tavily", "th-c", first: true)
      assert Keys.in_use("tavily", Settings.keys("tavily")) == nil
    end
  end

  test "a key saved both as the main key and as a backup is listed once" do
    :ok = Settings.put_secret("brain", "sk_first_0000000001")
    :ok = Settings.add_key("brain", "sk_twice_0000000002")
    # Earlier versions could save a backup again as the main key.
    :ok = Settings.put_secret("brain", "sk_twice_0000000002")

    assert Settings.keys("brain") == ["sk_twice_0000000002"]
    assert [%{masked: "sk_••••0002"}] = Settings.key_list("brain")
  end

  test "cohere keys are encrypted, masked and take backups" do
    assert :ok = Settings.put_secret("cohere", "coTestKeyAbcd1234")
    assert hd(Settings.keys("cohere")) == "coTestKeyAbcd1234"
    assert masked("cohere") == ["••••1234"]

    assert :ok = Settings.add_key("cohere", "coTestKeyBackup5678")
    assert Settings.keys("cohere") == ["coTestKeyAbcd1234", "coTestKeyBackup5678"]
    assert masked("cohere") == ["••••1234", "••••5678"]

    %{rows: [[raw]]} = Repo.query!("SELECT secrets FROM settings WHERE id = 1")
    refute raw =~ "coTestKey"
  end

  test "put deep-merges" do
    Phoenix.PubSub.subscribe(Iexcat.PubSub, "settings")
    assert :ok = Settings.put(["mouth", "speed"], 1.1)
    assert_receive {:settings_changed}
    assert Settings.get()["mouth"]["speed"] == 1.1
    assert Settings.get()["mouth"]["model"] == "eleven_flash_v2_5"
  end

  describe "Brain providers" do
    setup do
      :ok = Settings.put(["brain", "base_url"], "https://one.example/v1")
      :ok = Settings.put(["brain", "model"], "model-1")
      :ok = Settings.add_key("brain", "sk-one-0001")
      {:ok, id} = Settings.add_brain()
      %{id: id}
    end

    test "the stored one is the first and the default; adding one doesn't switch", %{id: id} do
      settings = Settings.get()
      assert id =~ ~r/\Abrain_[0-9a-f]{8}\z/
      assert Settings.brain_ids(settings) == ["brain", id]

      assert %{"id" => "brain", "label" => "one.example", "model" => "model-1"} =
               Settings.brain(settings)

      assert %{"id" => ^id, "label" => "New provider", "format" => "openai_chat", "model" => ""} =
               Settings.brain(settings, id)
    end

    test "each has its own settings and keys", %{id: id} do
      :ok = Settings.put([id, "name"], "Work")
      :ok = Settings.put([id, "model"], "model-2")
      :ok = Settings.add_key(id, "sk-two-0002")
      :ok = Settings.add_key(id, "sk-two-0003")
      :ok = Settings.put(["brain_id"], id)

      assert %{"id" => ^id, "label" => "Work", "model" => "model-2"} =
               Settings.brain(Settings.get())

      assert Settings.brain(Settings.get(), "brain")["model"] == "model-1"
      assert Settings.keys(id) == ["sk-two-0002", "sk-two-0003"]
      assert Settings.keys("brain") == ["sk-one-0001"]

      assert {:error, %{provider: :brain}} = Keys.with_rotation(id, [], fn _key -> :ok end)
    end

    test "removing one takes its settings and keys; the last one stays", %{id: id} do
      :ok = Settings.put([id, "model"], "model-2")
      :ok = Settings.add_key(id, "sk-two-0002")
      :ok = Settings.add_key("brain", "sk-one-0004")

      # The default one: the first one left takes its place.
      assert Settings.delete_brain("brain") == :ok
      settings = Settings.get()
      assert Settings.brain_ids(settings) == [id]
      assert settings["brain_id"] == id
      assert Settings.brain(settings)["model"] == "model-2"
      assert Settings.keys("brain") == []
      assert Map.keys(Settings.row().secrets) |> Enum.sort() == [id, id <> "_backups"]
      refute Map.has_key?(Settings.row().data, "brain")

      assert Settings.delete_brain(id) == {:error, :last}
      assert Settings.keys(id) == ["sk-two-0002"]
    end

    test "removing another one keeps the default, and only a provider can be removed",
         %{id: id} do
      :ok = Settings.add_key("groq", "gsk_kept_0000")
      assert Settings.delete_brain("groq") == :ok
      assert Settings.keys("groq") == ["gsk_kept_0000"]

      assert Settings.delete_brain(id) == :ok
      assert Settings.brain_ids(Settings.get()) == ["brain"]
      assert Settings.brain(Settings.get())["model"] == "model-1"
    end
  end

  describe "for_session/1" do
    setup do
      :ok = Settings.put(["brain", "model"], "model-1")
      :ok = Settings.put(["brain", "effort"], "low")
      {:ok, id} = Settings.add_brain()
      :ok = Settings.put([id, "model"], "model-2")
      %{id: id}
    end

    defp for_choices(choices),
      do: Settings.for_session(%Iexcat.Sessions.Session{choices: choices})

    test "without choices it is the settings" do
      assert for_choices(%{}) == Settings.get()
    end

    test "choices replace only what they name", %{id: id} do
      settings = for_choices(%{"brain" => %{"id" => "brain", "model" => "own"}})

      assert %{"id" => "brain", "model" => "own", "effort" => "low"} = Settings.brain(settings)

      settings =
        for_choices(%{
          "brain" => %{"id" => id, "effort" => "max"},
          "answers" => %{"length" => "long"},
          "mouth" => %{"voice_id" => "v1", "voice_name" => "Sarah"}
        })

      assert %{"id" => ^id, "model" => "model-2", "effort" => "max"} = Settings.brain(settings)
      assert settings["answers"]["length"] == "long"
      assert %{"voice_id" => "v1", "speed" => 1.0} = settings["mouth"]
    end

    test "memory and search are off only for the Brain that refused tools", %{id: id} do
      refused = Map.take(Settings.brain(Settings.get()), ~w(id format base_url model effort))
      on? = fn settings -> {settings["memory"]["enabled"], settings["search"]["enabled"]} end
      both = on?.(Settings.get())

      assert on?.(for_choices(%{"no_tools" => refused})) == {false, false}

      for brain <- [
            %{"id" => id},
            %{"id" => "brain", "model" => "own"},
            %{"id" => "brain", "effort" => "max"}
          ] do
        assert on?.(for_choices(%{"no_tools" => refused, "brain" => brain})) == both
      end

      :ok = Settings.put(["brain", "model"], "model-3")
      assert on?.(for_choices(%{"no_tools" => refused})) == both
    end

    test "a removed provider's choice is ignored whole", %{id: id} do
      :ok = Settings.delete_brain(id)

      settings =
        for_choices(%{
          "brain" => %{"id" => id, "model" => "own", "effort" => "max"},
          "answers" => %{"length" => "long"}
        })

      assert %{"id" => "brain", "model" => "model-1", "effort" => "low"} =
               Settings.brain(settings)

      assert settings["answers"]["length"] == "long"
    end
  end
end
