defmodule Nous.UrlGuardTest do
  use ExUnit.Case, async: true

  alias Nous.UrlGuard

  describe "host allow-list" do
    test "checks exact names and wildcard subdomains case-insensitively before DNS" do
      opts = [allowed_hosts: ["API.Example", "*.Docs.Example"], allow_private_hosts: true]

      for host <- ["api.example", "A.DOCS.example", "a.b.docs.example"] do
        assert {:ok, _, nil} = UrlGuard.validate_pinned("https://#{host}/", opts)
      end

      for host <- ["docs.example", "evildocs.example", "docs.example.evil", "a.api.example"] do
        assert {:error, reason} = UrlGuard.validate_pinned("https://#{host}/", opts)
        assert reason =~ "not allowed"
      end
    end

    test "an exact match cannot bypass the private address blocklist" do
      assert {:error, reason} =
               UrlGuard.validate_pinned("http://169.254.169.254/",
                 allowed_hosts: ["169.254.169.254"]
               )

      assert reason =~ "private/loopback/link-local"
    end
  end

  describe "validate/2" do
    test "accepts a public https URL" do
      assert {:ok, _uri} = UrlGuard.validate("https://example.com/foo")
    end

    test "rejects file:// scheme" do
      # file:/// has no authority, so URI returns "no host" - either failure
      # mode is acceptable, both block the SSRF.
      assert {:error, reason} = UrlGuard.validate("file://localhost/etc/passwd")
      assert reason =~ "scheme"
    end

    test "rejects gopher:// scheme" do
      assert {:error, reason} = UrlGuard.validate("gopher://example.com/foo")
      assert reason =~ ~s(scheme "gopher" is blocked)
    end

    test "rejects URLs without a scheme" do
      # "example.com/foo" has no authority at all, so URI parses the whole
      # thing as a path and the host check fires first. The scheme-missing
      # branch is reached by the protocol-relative form below. Both refuse.
      assert {:error, reason} = UrlGuard.validate("example.com/foo")
      assert reason =~ "no host"

      assert {:error, reason} = UrlGuard.validate("//example.com/foo")
      assert reason =~ "must include a scheme"
    end

    test "rejects URLs without a host" do
      assert {:error, reason} = UrlGuard.validate("https:///")
      assert reason =~ "no host"
    end

    test "rejects AWS metadata IP (169.254.169.254)" do
      assert {:error, reason} = UrlGuard.validate("http://169.254.169.254/latest/meta-data/")
      assert reason =~ "private/loopback/link-local"
    end

    test "rejects loopback (127.0.0.1)" do
      assert {:error, reason} = UrlGuard.validate("http://127.0.0.1:8080/")
      assert reason =~ "private/loopback/link-local"
    end

    test "rejects RFC1918 private ranges" do
      for host <- ["10.0.0.1", "192.168.1.1", "172.16.0.1"] do
        assert {:error, reason} = UrlGuard.validate("http://#{host}/")
        assert reason =~ "private/loopback/link-local"
        # The message names the offending host, so a copy/paste regression that
        # checked the wrong URL would be visible.
        assert reason =~ host
      end
    end

    test "rejects IPv6 loopback ::1" do
      assert {:error, reason} = UrlGuard.validate("http://[::1]/")
      assert reason =~ "private/loopback/link-local"
    end

    test "rejects IPv6 unspecified ::" do
      assert {:error, reason} = UrlGuard.validate("http://[::]/")
      assert reason =~ "private/loopback/link-local"
    end

    test "rejects IPv4-mapped IPv6 pointing at cloud metadata" do
      # ::ffff:169.254.169.254 must normalize to the v4 blocklist, not slip
      # through the IPv6 catch-all.
      assert {:error, reason} = UrlGuard.validate("http://[::ffff:169.254.169.254]/")
      assert reason =~ "private/loopback/link-local"
    end

    test "rejects IPv4-mapped IPv6 loopback" do
      assert {:error, reason} = UrlGuard.validate("http://[::ffff:127.0.0.1]/")
      assert reason =~ "private/loopback/link-local"
    end

    test "rejects IPv6 link-local fe80::/10" do
      assert {:error, reason} = UrlGuard.validate("http://[fe80::1]/")
      assert reason =~ "private/loopback/link-local"
    end

    test "rejects NAT64-embedded metadata (64:ff9b::169.254.169.254)" do
      assert {:error, reason} = UrlGuard.validate("http://[64:ff9b::a9fe:a9fe]/")
      assert reason =~ "private/loopback/link-local"
    end

    test "rejects 6to4-embedded metadata (2002:a9fe:a9fe::)" do
      # 2002::/16 embeds a v4 address in the next 32 bits; a9fe:a9fe is
      # 169.254.169.254, so this must trip the v4 blocklist.
      assert {:error, reason} = UrlGuard.validate("http://[2002:a9fe:a9fe::]/")
      assert reason =~ "private/loopback/link-local"
    end

    test "rejects IPv6 multicast ff00::/8" do
      for addr <- ["ff00::1", "ff02::1", "ffff::1"] do
        assert {:error, reason} = UrlGuard.validate("http://[#{addr}]/")
        assert reason =~ "private/loopback/link-local"
      end
    end

    test "rejects IPv6 deprecated site-local fec0::/10" do
      for addr <- ["fec0::1", "feff::1"] do
        assert {:error, reason} = UrlGuard.validate("http://[#{addr}]/")
        assert reason =~ "private/loopback/link-local"
      end
    end

    test "rejects Teredo tunneling 2001::/32" do
      for addr <- ["2001::1", "2001:0:4136:e378:8000:63bf:3fff:fdd2"] do
        assert {:error, reason} = UrlGuard.validate("http://[#{addr}]/")
        assert reason =~ "private/loopback/link-local"
      end
    end

    test "rejects local-use NAT64 64:ff9b:1::/48" do
      for addr <- ["64:ff9b:1::1", "64:ff9b:1:abcd::a9fe:a9fe"] do
        assert {:error, reason} = UrlGuard.validate("http://[#{addr}]/")
        assert reason =~ "private/loopback/link-local"
      end
    end

    test "rejects discard-only 100::/64" do
      assert {:error, reason} = UrlGuard.validate("http://[100::1]/")
      assert reason =~ "private/loopback/link-local"
    end

    test "rejects documentation range 2001:db8::/32" do
      for addr <- ["2001:db8::1", "2001:db8:ffff::1"] do
        assert {:error, reason} = UrlGuard.validate("http://[#{addr}]/")
        assert reason =~ "private/loopback/link-local"
      end
    end

    test "accepts public IPv6 literals outside blocked ranges" do
      for addr <- ["2606:4700:4700::1111", "2001:4860:4860::8888"] do
        assert {:ok, _uri} = UrlGuard.validate("https://[#{addr}]/")
      end
    end

    test "rejects alternate-encoding IP forms for loopback/metadata" do
      # Classic SSRF bypasses: the host is an obfuscated encoding of a blocked
      # address. The BEAM resolver expands decimal/hex/octal integer hosts to
      # their real address, which then trips the private/loopback blocklist; the
      # %2F form fails to resolve. All must be refused, never fetched.
      bypasses = [
        # 0x7f000001 -> 127.0.0.1 (hex)
        "http://0x7f000001/",
        # 2130706433 -> 127.0.0.1 (decimal)
        "http://2130706433/",
        # 0177.0.0.1 -> 127.0.0.1 (octal first octet)
        "http://0177.0.0.1/",
        # url-encoded slash smuggled into the metadata authority
        "http://169.254.169.254%2F"
      ]

      for url <- bypasses do
        assert {:error, reason} = UrlGuard.validate(url), "expected #{url} to be refused"

        # Unlike the IP-literal cases above, which stage catches these depends
        # on the host resolver: an expanding resolver hands back 127.0.0.1 and
        # the blocklist fires, a strict one fails to resolve the bogus name.
        # Either is a correct refusal; a scheme- or parse-stage rejection is
        # NOT, because it would mean the host was never examined and the same
        # address in a plain dotted-quad wrapper could slip through.
        assert reason =~ "private/loopback/link-local" or reason =~ "Could not resolve",
               "#{url} was refused at the wrong stage: #{reason}"
      end
    end

    test "allows private hosts when allow_private_hosts: true" do
      assert {:ok, _} = UrlGuard.validate("http://127.0.0.1/", allow_private_hosts: true)
    end

    test "non-binary input is rejected" do
      assert {:error, reason} = UrlGuard.validate(123)
      assert reason =~ "must be a string"
    end
  end

  describe "validate_pinned/2 (DNS-rebinding defense)" do
    test "returns a validated IP to pin the connection to" do
      assert {:ok, %URI{host: "1.1.1.1"}, {1, 1, 1, 1}} =
               UrlGuard.validate_pinned("https://1.1.1.1/foo")
    end

    test "rejects a blocked address (no IP returned to pin)" do
      assert {:error, reason} = UrlGuard.validate_pinned("http://169.254.169.254/")
      assert reason =~ "private/loopback/link-local"
    end

    test "rejects IPv4-mapped IPv6 metadata via pinned path too" do
      assert {:error, reason} = UrlGuard.validate_pinned("http://[::ffff:169.254.169.254]/")
      assert reason =~ "private/loopback/link-local"
    end

    test "rejects newly closed IPv6 ranges via pinned path too" do
      for addr <- ["ff02::1", "fec0::1", "2001::1", "64:ff9b:1::1", "100::1", "2001:db8::1"] do
        assert {:error, reason} = UrlGuard.validate_pinned("http://[#{addr}]/")
        assert reason =~ "private/loopback/link-local"
      end
    end

    test "skips resolution and returns nil IP when allow_private_hosts: true" do
      assert {:ok, %URI{}, nil} =
               UrlGuard.validate_pinned("http://127.0.0.1/", allow_private_hosts: true)
    end
  end

  # The escape hatch that lets Bypass-backed tests reach 127.0.0.1 lives in
  # address_blocked?/1. Pin the default so a future refactor cannot quietly
  # ship a non-empty allowlist and silently open loopback to every caller.
  describe ":url_guard_allow_ips escape hatch" do
    test "defaults to empty, so loopback is still blocked with no config set" do
      assert Application.get_env(:nous, :url_guard_allow_ips, :unset) in [:unset, []]

      assert {:error, reason} = UrlGuard.validate("http://127.0.0.1/")
      assert reason =~ "private/loopback/link-local"

      assert {:error, reason} = UrlGuard.validate_pinned("http://127.0.0.1/")
      assert reason =~ "private/loopback/link-local"
    end
  end
end
