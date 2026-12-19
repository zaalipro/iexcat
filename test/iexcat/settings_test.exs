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

  test "put deep-merges" do
    Phoenix.PubSub.subscribe(Iexcat.PubSub, "settings")
    assert :ok = Settings.put(["mouth", "speed"], 1.1)
    assert_receive {:settings_changed}
    assert Settings.get()["mouth"]["speed"] == 1.1
    assert Settings.get()["mouth"]["model"] == "eleven_flash_v2_5"
  end
end
