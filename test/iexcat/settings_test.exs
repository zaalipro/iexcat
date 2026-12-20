defmodule Iexcat.SettingsTest do
  use Iexcat.DataCase

  alias Iexcat.Settings

  test "defaults are returned when nothing is stored" do
    assert Settings.get()["memory"]["compact_at"] == 500_000
  end

  test "secrets are stored encrypted" do
    assert :ok = Settings.put_secret("groq", "gsk_abc123456789")
    assert Settings.get_secret("groq") == "gsk_abc123456789"

    %{rows: [[raw]]} = Repo.query!("SELECT secrets FROM settings WHERE id = 1")
    refute raw =~ "gsk_abc"

    assert Settings.masked_secret("groq") == "gsk_••••6789"

    # A `_` inside a key body must not reveal the start of the key.
    assert :ok = Settings.put_secret("brain", "sk-proj-Ab3dE_f9GhwXyz")
    assert Settings.masked_secret("brain") == "••••wXyz"
  end

  test "short secrets never appear in full in a masked hint" do
    :ok = Settings.put_secret("brain", "abcd")
    assert Settings.masked_secret("brain") == "••••"
  end

  test "backup keys keep their order, refuse duplicates and stop at five" do
    assert Settings.keys("groq") == []
    assert Settings.masked_backup_keys("groq") == []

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

    assert Settings.masked_backup_keys("groq") == ["gsk_••••1111", "gsk_••••2222"]

    assert {:error, :duplicate} = Settings.add_backup_key("groq", "gsk_main_key_0000")
    assert {:error, :duplicate} = Settings.add_backup_key("groq", "gsk_backup_two_2222")

    for n <- 3..5,
        do: assert(:ok = Settings.add_backup_key("groq", "gsk_backup_#{n}_#{n}#{n}#{n}#{n}"))

    assert {:error, :too_many} = Settings.add_backup_key("groq", "gsk_backup_6_6666")
    assert length(Settings.masked_backup_keys("groq")) == 5

    assert :ok = Settings.delete_backup_key("groq", 0)

    assert Enum.take(Settings.keys("groq"), 3) == [
             "gsk_main_key_0000",
             "gsk_backup_two_2222",
             "gsk_backup_3_3333"
           ]

    assert :ok = Settings.delete_backup_key("groq", 99)
    assert length(Settings.keys("groq")) == 5

    # Each provider has its own list.
    assert Settings.keys("elevenlabs") == []
    assert :ok = Settings.add_backup_key("brain", "sk-proj-Ab3dE_f9GhwXyz")
    assert Settings.masked_backup_keys("brain") == ["••••wXyz"]

    %{rows: [[raw]]} = Repo.query!("SELECT secrets FROM settings WHERE id = 1")
    refute raw =~ "gsk_backup"
    refute raw =~ "Ab3dE"
  end

  test "cohere keys are encrypted, masked and take backups" do
    assert :ok = Settings.put_secret("cohere", "coTestKeyAbcd1234")
    assert Settings.get_secret("cohere") == "coTestKeyAbcd1234"
    assert Settings.masked_secret("cohere") == "••••1234"

    assert :ok = Settings.add_backup_key("cohere", "coTestKeyBackup5678")
    assert Settings.keys("cohere") == ["coTestKeyAbcd1234", "coTestKeyBackup5678"]
    assert Settings.masked_backup_keys("cohere") == ["••••5678"]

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
