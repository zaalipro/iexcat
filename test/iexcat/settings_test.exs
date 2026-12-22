defmodule Iexcat.SettingsTest do
  use Iexcat.DataCase

  alias Iexcat.{Keys, Settings}

  defp masked(name), do: Enum.map(Settings.key_list(name).keys, & &1.masked)

  test "defaults are returned when nothing is stored" do
    assert Settings.get()["memory"]["compact_at"] == 500_000
    assert Settings.get()["search"] == %{"enabled" => true, "tavily_url" => nil}
  end

  test "tavily tokens and brave keys are stored like the other keys" do
    :ok = Settings.put_secret("tavily", "th-main-0001")
    :ok = Settings.add_backup_key("tavily", "th-backup-0002")
    :ok = Settings.put_secret("brave", "BSAmainKey0003")

    assert Settings.keys("tavily") == ["th-main-0001", "th-backup-0002"]
    assert Settings.keys("brave") == ["BSAmainKey0003"]
    assert masked("brave") == ["••••0003"]

    %{rows: [[raw]]} = Repo.query!("SELECT secrets FROM settings WHERE id = 1")
    refute raw =~ "th-main" or raw =~ "BSAmain"
  end

  test "secrets are stored encrypted" do
    assert :ok = Settings.put_secret("groq", "gsk_abc123456789")
    assert Settings.get_secret("groq") == "gsk_abc123456789"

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

  test "backup keys keep their order, refuse duplicates and stop at five" do
    assert Settings.keys("groq") == []
    assert masked("groq") == []

    # A backup without a main key still counts.
    assert :ok = Settings.add_backup_key("groq", "gsk_backup_one_1111")
    assert Settings.keys("groq") == ["gsk_backup_one_1111"]

    :ok = Settings.put_secret("groq", "gsk_main_key_0000")
    assert :ok = Settings.add_backup_key("groq", "  gsk_backup_two_2222 ")

    assert Settings.keys("groq") == [
             "gsk_main_key_0000",
             "gsk_backup_one_1111",
             "gsk_backup_two_2222"
           ]

    assert masked("groq") == ["gsk_••••0000", "gsk_••••1111", "gsk_••••2222"]

    assert {:error, :duplicate} = Settings.add_backup_key("groq", "gsk_main_key_0000")
    assert {:error, :duplicate} = Settings.add_backup_key("groq", "gsk_backup_two_2222")

    for n <- 3..5,
        do: assert(:ok = Settings.add_backup_key("groq", "gsk_backup_#{n}_#{n}#{n}#{n}#{n}"))

    assert {:error, :too_many} = Settings.add_backup_key("groq", "gsk_backup_6_6666")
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
    assert :ok = Settings.add_backup_key("brain", "sk-proj-Ab3dE_f9GhwXyz")
    assert masked("brain") == ["••••wXyz"]

    %{rows: [[raw]]} = Repo.query!("SELECT secrets FROM settings WHERE id = 1")
    refute raw =~ "gsk_backup"
    refute raw =~ "Ab3dE"
  end

  describe "the key list" do
    setup do
      :ok = Settings.put_secret("groq", "gsk_key_a_000000aaaa")
      :ok = Settings.add_backup_key("groq", "gsk_key_b_000000bbbb")
      :ok = Settings.add_backup_key("groq", "gsk_key_c_000000cccc")
      Phoenix.PubSub.subscribe(Iexcat.PubSub, "settings")
      %{list: Settings.key_list("groq")}
    end

    test "is masked, with ids and a version that reveal no key", %{list: list} do
      assert Enum.map(list.keys, & &1.masked) == ["gsk_••••aaaa", "gsk_••••bbbb", "gsk_••••cccc"]

      ids = Enum.map(list.keys, & &1.id)
      assert length(Enum.uniq(ids)) == 3

      for token <- [list.version | ids] do
        assert token =~ ~r/\A[0-9a-f]{16}\z/
        refute token =~ "aaaa" or token =~ "gsk"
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

      # Ids stay with their key; the version changes with the order.
      :ok = Settings.reorder_keys("groq", [2, 0, 1], list.version)
      reordered = Settings.key_list("groq")

      assert Enum.map(reordered.keys, & &1.id) == [
               Enum.at(ids, 2),
               Enum.at(ids, 0),
               Enum.at(ids, 1)
             ]

      refute reordered.version == list.version
    end

    test "reorders, and the new first key is the main key", %{list: list} do
      assert :ok = Settings.reorder_keys("groq", [1, 2, 0], list.version)
      assert_received {:secrets_changed, "groq", _}

      assert Settings.keys("groq") == [
               "gsk_key_b_000000bbbb",
               "gsk_key_c_000000cccc",
               "gsk_key_a_000000aaaa"
             ]

      assert Settings.get_secret("groq") == "gsk_key_b_000000bbbb"
      assert Settings.backup_keys("groq") == ["gsk_key_c_000000cccc", "gsk_key_a_000000aaaa"]
    end

    test "refuses a reorder of a list that changed since", %{list: list} do
      :ok = Settings.add_backup_key("groq", "gsk_key_d_000000dddd")
      assert_received {:secrets_changed, "groq", _}

      assert {:error, :stale} = Settings.reorder_keys("groq", [1, 0, 2], list.version)
      assert {:error, :stale} = Settings.reorder_keys("groq", [1, 0, 2, 3], "0000000000000000")
      refute_received {:secrets_changed, _, _}
      assert hd(Settings.keys("groq")) == "gsk_key_a_000000aaaa"
    end

    test "refuses an order that isn't a permutation of the list", %{list: list} do
      # Whole-number floats compare equal to integers under ==.
      for order <- [
            [0, 1],
            [0, 1, 1],
            [0, 1, 2, 3],
            [1, 2, 3],
            ["1", "0", "2"],
            [],
            [0, 1.0, 2],
            [0.0, 1, 2]
          ] do
        assert {:error, :stale} = Settings.reorder_keys("groq", order, list.version)
      end

      refute_received {:secrets_changed, _, _}
      assert Settings.key_list("groq") == list
    end

    test "removing the first key promotes the next; removing the last clears it", %{list: list} do
      [a, b, c] = Enum.map(list.keys, & &1.id)

      assert :ok = Settings.delete_key("groq", a)
      assert_received {:secrets_changed, "groq", _}
      assert Settings.get_secret("groq") == "gsk_key_b_000000bbbb"
      assert Settings.keys("groq") == ["gsk_key_b_000000bbbb", "gsk_key_c_000000cccc"]

      # Ids name keys, not places: one seen before a removal still works.
      assert :ok = Settings.delete_key("groq", c)
      assert Settings.keys("groq") == ["gsk_key_b_000000bbbb"]

      assert :ok = Settings.delete_key("groq", b)
      assert Settings.keys("groq") == []
      assert Settings.get_secret("groq") == nil
      assert Settings.key_list("groq").keys == []
    end

    test "removing a key that is already gone writes nothing", %{list: list} do
      [a | _] = Enum.map(list.keys, & &1.id)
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

      :ok = Settings.reorder_keys("groq", [1, 0, 2], list.version)
      assert Keys.in_use("groq", Settings.keys("groq")) == nil
    end
  end

  describe "put_first_key/2" do
    setup do
      :ok = Settings.put_secret("tavily", "th-a")
      :ok = Settings.add_backup_key("tavily", "th-b")
      Phoenix.PubSub.subscribe(Iexcat.PubSub, "settings")
    end

    test "makes the value the main key and keeps the others, in order, as backups" do
      assert :ok = Settings.put_first_key("tavily", "  th-new\n")
      assert_received {:secrets_changed, "tavily", _}
      assert Settings.keys("tavily") == ["th-new", "th-a", "th-b"]
      assert Settings.get_secret("tavily") == "th-new"

      # A key already in the list moves to the top instead of being listed twice.
      assert :ok = Settings.put_first_key("tavily", "th-b")
      assert Settings.keys("tavily") == ["th-b", "th-new", "th-a"]
      assert Settings.backup_keys("tavily") == ["th-new", "th-a"]
    end

    test "refuses a seventh key and writes nothing" do
      for n <- 3..6 do
        :ok = Settings.add_backup_key("tavily", "th-#{n}")
        assert_received {:secrets_changed, "tavily", _}
      end

      full = ["th-a", "th-b", "th-3", "th-4", "th-5", "th-6"]

      assert {:error, :too_many} = Settings.put_first_key("tavily", "th-7")
      refute_received {:secrets_changed, _, _}
      assert Settings.keys("tavily") == full

      # One of the six moves up all the same.
      assert :ok = Settings.put_first_key("tavily", "th-6")
      assert Settings.keys("tavily") == ["th-6", "th-a", "th-b", "th-3", "th-4", "th-5"]
    end

    test "forgets which key last worked" do
      :ets.delete(Keys, "tavily")
      assert :ok = Keys.with_rotation("tavily", Settings.keys("tavily"), fn _key -> :ok end)
      assert Keys.in_use("tavily", Settings.keys("tavily")) == 0

      :ok = Settings.put_first_key("tavily", "th-c")
      assert Keys.in_use("tavily", Settings.keys("tavily")) == nil
    end
  end

  test "a key saved both as the main key and as a backup is listed once" do
    :ok = Settings.put_secret("brain", "sk_first_0000000001")
    :ok = Settings.add_backup_key("brain", "sk_twice_0000000002")
    # Earlier versions could save a backup again as the main key.
    :ok = Settings.put_secret("brain", "sk_twice_0000000002")

    assert Settings.keys("brain") == ["sk_twice_0000000002"]
    assert [%{masked: "sk_••••0002"}] = Settings.key_list("brain").keys
  end

  test "cohere keys are encrypted, masked and take backups" do
    assert :ok = Settings.put_secret("cohere", "coTestKeyAbcd1234")
    assert Settings.get_secret("cohere") == "coTestKeyAbcd1234"
    assert masked("cohere") == ["••••1234"]

    assert :ok = Settings.add_backup_key("cohere", "coTestKeyBackup5678")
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
end
