defmodule Iexcat.Secrets do
  @moduledoc "AES-256-GCM encryption for stored API keys."

  @aad "iexcat-secret"

  @doc "Encrypts `plain`. Returns base64 of IV(12) <> tag(16) <> ciphertext."
  @spec encrypt(binary()) :: binary()
  def encrypt(plain) when is_binary(plain) do
    iv = :crypto.strong_rand_bytes(12)
    {ciphertext, tag} = :crypto.crypto_one_time_aead(:aes_256_gcm, key(), iv, plain, @aad, true)
    Base.encode64(iv <> tag <> ciphertext)
  end

  @spec decrypt(binary()) :: {:ok, binary()} | :error
  def decrypt(blob) when is_binary(blob) do
    with {:ok, <<iv::binary-12, tag::binary-16, ciphertext::binary>>} <- Base.decode64(blob),
         plain when is_binary(plain) <-
           :crypto.crypto_one_time_aead(:aes_256_gcm, key(), iv, ciphertext, @aad, tag, false) do
      {:ok, plain}
    else
      _ -> :error
    end
  end

  def decrypt(_), do: :error

  @doc """
  A short, stable tag for `data`: 16 hex characters of an HMAC-SHA256 under a
  key derived from the encryption key, so even a short key can't be guessed
  back from its tag.
  """
  @spec tag(binary()) :: String.t()
  def tag(data) when is_binary(data) do
    tag_key = :crypto.mac(:hmac, :sha256, key(), "iexcat-tag")

    :hmac
    |> :crypto.mac(:sha256, tag_key, data)
    |> binary_part(0, 8)
    |> Base.encode16(case: :lower)
  end

  defp key, do: Application.fetch_env!(:iexcat, :encryption_key)
end
