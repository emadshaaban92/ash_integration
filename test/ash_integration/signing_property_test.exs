defmodule AshIntegration.Transport.SigningPropertyTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias AshIntegration.Transport.Signing

  @algorithms %{sha256: :sha256, sha1: :sha, sha512: :sha512}

  # Every property signs arbitrary BYTES, not just JSON: the receiver verifies over what
  # it got off the wire, so one byte altered on the way to the MAC is a silent 401.

  property "a stripe signature verifies over the exact body bytes" do
    check all secret <- secret(), body <- binary(), now <- now() do
      scheme = {:stripe, %{secret: secret, header_name: "Stripe-Signature"}}

      assert {:ok, %{headers: [{"stripe-signature", header}], body: :keep, url: :keep}} =
               Signing.compute(scheme, ctx(body, now))

      assert ["t=" <> timestamp, "v1=" <> signature] = String.split(header, ",")
      assert timestamp == Integer.to_string(now)

      assert signature ==
               Base.encode16(hmac(:sha256, secret, "#{timestamp}.#{body}"), case: :lower)
    end
  end

  property "a custom scheme's default signature verifies, in every algorithm and encoding" do
    check all secret <- secret(),
              body <- binary(),
              now <- now(),
              algorithm <- algorithm(),
              encoding <- member_of([:hex, :base64, :base64url]) do
      scheme = custom("", secret, algorithm: algorithm, encoding: encoding)

      assert {:ok, %{headers: [{"x-signature", signature}], body: :keep, url: :keep}} =
               Signing.compute(scheme, ctx(body, now))

      assert decode(signature, encoding) == hmac(algorithm, secret, "#{now}.#{body}")
    end
  end

  property "the bytes a callback builds are the bytes that get signed" do
    source = """
    function content(ctx) return ctx.body .. "\\0" .. ctx.method end
    function string_to_sign(ctx)
      return ctx.body .. "\\n" .. ctx.now.unix_seconds .. "\\n" .. ctx.digest .. ctx.digest_base64
    end
    function headers(ctx) return { ["x-sig"] = ctx.signature, ["x-digest"] = ctx.digest } end
    """

    check all secret <- secret(), body <- binary(), now <- now(), algorithm <- algorithm() do
      digest = :crypto.hash(@algorithms[algorithm], body <> <<0>> <> "POST")
      hex = Base.encode16(digest, case: :lower)
      string_to_sign = "#{body}\n#{now}\n#{hex}#{Base.encode64(digest)}"

      assert {:ok, %{headers: headers}} =
               Signing.compute(custom(source, secret, algorithm: algorithm), ctx(body, now))

      assert Map.new(headers) == %{
               "x-digest" => hex,
               "x-sig" => Base.encode16(hmac(algorithm, secret, string_to_sign), case: :lower)
             }
    end
  end

  property "changing any one byte of the body changes the signature" do
    check all secret <- secret(),
              body <- binary(min_length: 1),
              at <- integer(0..(byte_size(body) - 1)),
              delta <- integer(1..255),
              now <- now() do
      tampered =
        body
        |> :binary.bin_to_list()
        |> List.update_at(at, &rem(&1 + delta, 256))
        |> :binary.list_to_bin()

      for scheme <- [{:stripe, %{secret: secret, header_name: "s"}}, custom("", secret)] do
        assert {:ok, %{headers: signed}} = Signing.compute(scheme, ctx(body, now))
        assert {:ok, %{headers: ^signed}} = Signing.compute(scheme, ctx(body, now))
        assert {:ok, %{headers: forged}} = Signing.compute(scheme, ctx(tampered, now))
        assert forged != signed
      end
    end
  end

  # Walks everything reachable from the globals and the context, the only two places a
  # callback could find it.
  property "the secret is nowhere a callback can reach" do
    source = """
    local seen, found = {}, {}
    local function walk(value)
      if type(value) == "table" then
        if seen[value] then return end
        seen[value] = true
        for k, v in pairs(value) do walk(k) walk(v) end
      elseif type(value) == "string" then
        -- `utf8.charpattern` isn't valid UTF-8, which JSON can't carry.
        found[#found + 1] = value:gsub("[\\128-\\255]", "?")
      end
    end
    function body(ctx)
      walk(ctx) walk(_G)
      return { found = found }
    end
    """

    check all secret <- string(:alphanumeric, length: 24), max_runs: 25 do
      assert {:ok, %{body: json}} = Signing.compute(custom(source, secret), ctx("the body", 1))
      assert json =~ "the body"
      refute json =~ secret
    end
  end

  defp ctx(body, now), do: %{method: "POST", body: body, now: %{unix_seconds: now}}

  defp custom(source, secret, overrides \\ []) do
    base = %{secret: secret, source: source, runtime: :lua, algorithm: :sha256, encoding: :hex}
    {:custom, Map.merge(base, Map.new(overrides))}
  end

  defp secret, do: binary(min_length: 1)
  defp now, do: integer(0..4_000_000_000)
  defp algorithm, do: member_of(Map.keys(@algorithms))

  defp hmac(algorithm, secret, data), do: :crypto.mac(:hmac, @algorithms[algorithm], secret, data)

  defp decode(signature, :hex), do: Base.decode16!(signature, case: :lower)
  defp decode(signature, :base64), do: Base.decode64!(signature)
  defp decode(signature, :base64url), do: Base.url_decode64!(signature)
end
