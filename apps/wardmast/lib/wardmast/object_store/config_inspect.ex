defimpl Inspect, for: Wardmast.ObjectStore.Config do
  # Keep the secret key and session token out of `inspect/1`, logs and crash reports.
  def inspect(config, opts) do
    s3 =
      case config.s3 do
        nil ->
          nil

        s3 ->
          %{
            s3
            | secret_access_key: redact(s3.secret_access_key),
              session_token: redact(s3.session_token)
          }
      end

    Inspect.Any.inspect(%{config | s3: s3}, opts)
  end

  defp redact(nil), do: nil
  defp redact(_), do: "[REDACTED]"
end
