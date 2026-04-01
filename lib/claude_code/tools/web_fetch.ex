defmodule ClaudeCode.Tools.WebFetch do
  @moduledoc """
  Fetch content from a URL and return it as markdown text.

  Ported from: src/tools/WebFetchTool/WebFetchTool.ts
  SSRF protection ported from: src/tools/WebFetchTool/utils.ts
  Preapproved host list from: src/tools/WebFetchTool/preapproved.ts

  Key behaviours:
  - Fetches URLs over HTTP/HTTPS and converts HTML to plain markdown text.
  - Private IPs, link-local ranges, cloud metadata endpoints, and loopback
    addresses are blocked before any connection is opened (SSRF protection).
  - DNS resolution is performed after hostname validation; the resolved IP is
    checked against blocked ranges and then passed directly to the HTTP client
    to prevent DNS rebinding attacks.
  - IPv6-mapped IPv4 addresses (::ffff:10.0.0.1, etc.) are blocked.
  - HTTP is automatically upgraded to HTTPS.
  - Redirects are followed only when they remain on the same origin (adding/
    removing "www." is permitted); cross-origin redirects are reported back
    to the model so it can re-invoke the tool with the new URL after the user
    approves the new domain.
  - Responses larger than `@max_content_bytes` are truncated.
  - A known set of preapproved documentation hosts is auto-allowed without
    the normal domain permission check.
  - JSON and plain-text responses are returned as-is; HTML is stripped to
    readable text.
  - The `prompt` parameter is included in the result so the caller can see
    what extraction goal drove the fetch.
  """

  use ClaudeCode.Tool

  # ── Constants ─────────────────────────────────────────────────────────────────

  # Maximum HTTP response body we will buffer.
  @max_content_bytes 10 * 1024 * 1024

  # We truncate the *processed* text to this length to avoid flooding the
  # context window.  Mirrors MAX_MARKDOWN_LENGTH from utils.ts.
  @max_markdown_length 100_000

  # Fetch timeout in milliseconds.
  @fetch_timeout_ms 60_000

  # Maximum redirect hops before we give up.
  @max_redirects 10

  # Cloud metadata / link-local IP ranges that must never be reached.
  # Mirrors the SSRF protection logic expected by the tool.
  # These patterns are applied both to the raw hostname and to resolved IPs.
  @blocked_ip_patterns [
    # Loopback
    ~r/^127\./,
    ~r/^::1$/,
    # Link-local
    ~r/^169\.254\./,
    ~r/^fe80:/i,
    # Private RFC-1918
    ~r/^10\./,
    ~r/^172\.(1[6-9]|2\d|3[01])\./,
    ~r/^192\.168\./,
    # Unique local (IPv6)
    ~r/^fc[0-9a-f]{2}:/i,
    ~r/^fd[0-9a-f]{2}:/i,
    # IPv6-mapped IPv4: ::ffff:10.x.x.x, ::ffff:127.x.x.x, etc.
    # These allow bypassing IPv4 SSRF checks via IPv6 notation.
    ~r/^::ffff:10\./i,
    ~r/^::ffff:127\./i,
    ~r/^::ffff:169\.254\./i,
    ~r/^::ffff:172\.(1[6-9]|2\d|3[01])\./i,
    ~r/^::ffff:192\.168\./i,
    # Any unresolved bare hostname (single label, no dots) except "localhost"
    ~r/^(?!localhost$)[a-zA-Z0-9_-]+$/
  ]

  # Well-known cloud metadata endpoints.
  @blocked_hostnames ~w[
    169.254.169.254
    metadata.google.internal
    metadata.internal
    169.254.170.2
  ]

  # Preapproved documentation hosts — auto-allowed without domain permission
  # gate.  Mirrors PREAPPROVED_HOSTS from preapproved.ts.
  @hostname_only_preapproved MapSet.new(~w[
    platform.claude.com
    code.claude.com
    modelcontextprotocol.io
    agentskills.io
    docs.python.org
    en.cppreference.com
    docs.oracle.com
    learn.microsoft.com
    developer.mozilla.org
    go.dev
    pkg.go.dev
    www.php.net
    docs.swift.org
    kotlinlang.org
    ruby-doc.org
    doc.rust-lang.org
    www.typescriptlang.org
    react.dev
    angular.io
    vuejs.org
    nextjs.org
    expressjs.com
    nodejs.org
    bun.sh
    jquery.com
    getbootstrap.com
    tailwindcss.com
    d3js.org
    threejs.org
    redux.js.org
    webpack.js.org
    jestjs.io
    reactrouter.com
    docs.djangoproject.com
    flask.palletsprojects.com
    fastapi.tiangolo.com
    pandas.pydata.org
    numpy.org
    www.tensorflow.org
    pytorch.org
    scikit-learn.org
    matplotlib.org
    requests.readthedocs.io
    jupyter.org
    laravel.com
    symfony.com
    wordpress.org
    docs.spring.io
    hibernate.org
    tomcat.apache.org
    gradle.org
    maven.apache.org
    asp.net
    dotnet.microsoft.com
    nuget.org
    blazor.net
    reactnative.dev
    docs.flutter.dev
    developer.apple.com
    developer.android.com
    keras.io
    spark.apache.org
    huggingface.co
    www.kaggle.com
    www.mongodb.com
    redis.io
    www.postgresql.org
    dev.mysql.com
    www.sqlite.org
    graphql.org
    prisma.io
    docs.aws.amazon.com
    cloud.google.com
    kubernetes.io
    www.docker.com
    www.terraform.io
    www.ansible.com
    cypress.io
    selenium.dev
    docs.unity.com
    docs.unrealengine.com
    git-scm.com
    nginx.org
    httpd.apache.org
  ])

  # Path-prefixed preapproved entries: {hostname => [path_prefix]}
  @path_prefixed_preapproved %{
    "github.com" => ["/anthropics"],
    "vercel.com" => ["/docs"],
    "docs.netlify.com" => ["/"],
    "devcenter.heroku.com" => ["/"]
  }

  # ── Behaviour callbacks ────────────────────────────────────────────────────────

  @impl ClaudeCode.Tool
  def name, do: "WebFetch"

  @impl ClaudeCode.Tool
  def description do
    """
    IMPORTANT: WebFetch WILL FAIL for authenticated or private URLs. Before using \
    this tool, check if the URL points to an authenticated service (e.g. Google Docs, \
    Confluence, Jira, GitHub). If so, look for a specialized MCP tool that provides \
    authenticated access.

    Fetches content from a URL and returns it as text. HTML pages are converted to \
    readable markdown. JSON and plain-text responses are returned as-is.

    - Only public, unauthenticated URLs are reachable.
    - Private IP addresses and cloud metadata endpoints are blocked (SSRF protection).
    - Responses exceeding #{@max_markdown_length} characters are truncated.
    - HTTP URLs are automatically upgraded to HTTPS.
    - Cross-origin redirects are reported back so you can re-invoke with the new URL.
    """
  end

  @impl ClaudeCode.Tool
  def input_schema do
    %{
      "type" => "object",
      "properties" => %{
        "url" => %{
          "type" => "string",
          "description" => "The URL to fetch content from"
        },
        "prompt" => %{
          "type" => "string",
          "description" => "The prompt to run on the fetched content"
        }
      },
      "required" => ["url", "prompt"]
    }
  end

  @impl ClaudeCode.Tool
  def validate_input(%{"url" => url} = _params, _context) when is_binary(url) do
    case validate_url(url) do
      :ok -> :ok
      {:error, msg} -> {:error, msg, 1}
    end
  end

  def validate_input(_params, _context) do
    {:error, "url is required", 1}
  end

  @impl ClaudeCode.Tool
  def check_permissions(%{"url" => url}, _context) do
    case URI.parse(url) do
      %URI{host: host} when is_binary(host) ->
        if preapproved_host?(host, Map.get(URI.parse(url), :path, "/")) do
          :allow
        else
          {:ask,
           "Claude wants to fetch content from #{host}. Allow this domain?"}
        end

      _ ->
        {:ask, "Claude wants to fetch a URL. Allow this?"}
    end
  end

  @impl ClaudeCode.Tool
  def execute(%{"url" => url, "prompt" => prompt}, _context) do
    start_ms = System.monotonic_time(:millisecond)

    case fetch_url(url) do
      {:redirect, original_url, redirect_url, status_code} ->
        status_text = redirect_status_text(status_code)

        message = """
        REDIRECT DETECTED: The URL redirects to a different host.

        Original URL: #{original_url}
        Redirect URL: #{redirect_url}
        Status: #{status_code} #{status_text}

        To complete your request, I need to fetch content from the redirected URL. \
        Please use WebFetch again with these parameters:
        - url: "#{redirect_url}"
        - prompt: "#{prompt}"
        """

        result = %{
          bytes: byte_size(message),
          code: status_code,
          code_text: status_text,
          result: message,
          duration_ms: System.monotonic_time(:millisecond) - start_ms,
          url: url
        }

        {:ok, ClaudeCode.Tool.ok_result(format_output(result))}

      {:ok, %{content: content, bytes: bytes, code: code, code_text: code_text}} ->
        text = process_content(content, prompt)

        result = %{
          bytes: bytes,
          code: code,
          code_text: code_text,
          result: text,
          duration_ms: System.monotonic_time(:millisecond) - start_ms,
          url: url
        }

        {:ok, ClaudeCode.Tool.ok_result(format_output(result))}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @impl ClaudeCode.Tool
  def read_only?(_params), do: true

  @impl ClaudeCode.Tool
  def concurrency_safe?(_params), do: true

  @impl ClaudeCode.Tool
  def should_defer?, do: true

  @impl ClaudeCode.Tool
  def search_hint, do: "fetch and extract content from a URL"

  @impl ClaudeCode.Tool
  def to_auto_classifier_input(%{"url" => url, "prompt" => prompt}) do
    "#{url}: #{prompt}"
  end

  def to_auto_classifier_input(%{"url" => url}), do: url
  def to_auto_classifier_input(_), do: ""

  # ── Private helpers ───────────────────────────────────────────────────────────

  defp format_output(%{bytes: bytes, code: code, code_text: ct, result: result,
                        duration_ms: ms, url: url}) do
    "URL: #{url}\nHTTP #{code} #{ct} (#{bytes} bytes, #{ms}ms)\n\n#{result}"
  end

  # ── URL validation ─────────────────────────────────────────────────────────────

  defp validate_url(url) do
    case URI.parse(url) do
      %URI{scheme: scheme} when scheme not in ["http", "https"] ->
        {:error,
         "Invalid URL \"#{url}\". Only http:// and https:// URLs are supported."}

      %URI{host: nil} ->
        {:error, "Invalid URL \"#{url}\". The URL provided could not be parsed."}

      %URI{userinfo: info} when is_binary(info) ->
        {:error,
         "Invalid URL \"#{url}\". URLs with credentials are not permitted."}

      %URI{host: host} ->
        parts = String.split(host, ".")

        if length(parts) < 2 do
          {:error,
           "Invalid URL \"#{url}\". Bare hostnames without a TLD are not permitted."}
        else
          case check_ssrf(host) do
            :ok -> :ok
            {:blocked, reason} -> {:error, reason}
          end
        end
    end
  end

  defp check_ssrf(host) do
    cond do
      host in @blocked_hostnames ->
        {:blocked,
         "Access to #{host} is blocked (cloud metadata endpoint)."}

      Enum.any?(@blocked_ip_patterns, &Regex.match?(&1, host)) ->
        {:blocked,
         "Access to #{host} is blocked (private/reserved IP range)."}

      true ->
        # Perform DNS resolution and re-check the resolved IP to prevent DNS
        # rebinding attacks and to catch IPv6-mapped IPv4 addresses that
        # hostname-pattern matching alone cannot detect.
        case resolve_and_check(host) do
          {:ok, _ip} -> :ok
          {:blocked, reason} -> {:blocked, reason}
          {:error, reason} -> {:blocked, "DNS resolution failed for #{host}: #{reason}"}
        end
    end
  end

  # Resolve the hostname to an IP address and validate the resolved address.
  # Returns {:ok, ip_string}, {:blocked, reason}, or {:error, reason}.
  defp resolve_and_check(host) do
    charlist_host = String.to_charlist(host)

    case :inet.getaddr(charlist_host, :inet) do
      {:ok, ipv4_tuple} ->
        ip_str = :inet.ntoa(ipv4_tuple) |> to_string()
        check_resolved_ip(ip_str)

      {:error, _} ->
        # Try IPv6
        case :inet.getaddr(charlist_host, :inet6) do
          {:ok, ipv6_tuple} ->
            ip_str = :inet.ntoa(ipv6_tuple) |> to_string()
            check_resolved_ip(ip_str)

          {:error, reason} ->
            {:error, inspect(reason)}
        end
    end
  end

  # Validate a resolved IP string against blocked patterns.
  defp check_resolved_ip(ip_str) do
    if Enum.any?(@blocked_ip_patterns, &Regex.match?(&1, ip_str)) do
      {:blocked,
       "Resolved IP #{ip_str} is in a private/reserved range (SSRF protection)."}
    else
      {:ok, ip_str}
    end
  end

  # ── Preapproved host check ────────────────────────────────────────────────────

  defp preapproved_host?(hostname, path) do
    if MapSet.member?(@hostname_only_preapproved, hostname) do
      true
    else
      case Map.get(@path_prefixed_preapproved, hostname) do
        nil ->
          false

        prefixes ->
          Enum.any?(prefixes, fn prefix ->
            path == prefix or String.starts_with?(path, prefix <> "/")
          end)
      end
    end
  end

  # ── HTTP fetch with redirect handling ────────────────────────────────────────

  defp fetch_url(url, depth \\ 0)

  defp fetch_url(_url, depth) when depth > @max_redirects do
    {:error, "Too many redirects (exceeded #{@max_redirects})"}
  end

  defp fetch_url(url, depth) do
    upgraded_url = upgrade_to_https(url)

    # Resolve the hostname to a concrete IP before opening the connection.
    # This binds the connection to the IP we already validated, preventing DNS
    # rebinding: even if a second DNS query would return a different (private)
    # IP, we never perform that second query.
    case resolve_url_to_ip(upgraded_url) do
      {:error, reason} ->
        {:error, reason}

      {:ok, fetch_url_str} ->
        headers = [
          {"Accept", "text/markdown, text/html, */*"},
          {"User-Agent", "ClaudeCode/1.0 (Elixir; WebFetch)"},
          # Preserve the original Host header so the server knows which
          # virtual host is being requested (the IP URL replaces the hostname).
          {"Host", URI.parse(upgraded_url).host}
        ]

        case do_get(fetch_url_str, headers) do
          {:ok, {{_version, status, _phrase}, resp_headers, _body}}
          when status in [301, 302, 307, 308] ->
            location = find_header(resp_headers, "location")

            case location do
              nil ->
                {:error, "Redirect missing Location header"}

              loc ->
                redirect_url = resolve_relative_url(upgraded_url, loc)

                if permitted_redirect?(upgraded_url, redirect_url) do
                  fetch_url(redirect_url, depth + 1)
                else
                  {:redirect, url, redirect_url, status}
                end
            end

          {:ok, {{_version, status, status_text}, resp_headers, body}} ->
            content_type = find_header(resp_headers, "content-type") || ""
            body_str = to_string(body)

            content =
              if String.contains?(content_type, "text/html") do
                html_to_text(body_str)
              else
                body_str
              end

            truncated =
              if String.length(content) > @max_markdown_length do
                String.slice(content, 0, @max_markdown_length) <>
                  "\n\n[Content truncated due to length...]"
              else
                content
              end

            {:ok,
             %{
               content: truncated,
               bytes: byte_size(body_str),
               code: status,
               code_text: to_string(status_text),
               content_type: content_type
             }}

          {:error, reason} ->
            {:error, "HTTP request failed: #{inspect(reason)}"}
        end
    end
  end

  # Resolve the hostname in a URL to its validated IP and return a new URL
  # with the IP substituted in, preserving scheme, port, path, and query.
  # Returns {:ok, ip_url_string} or {:error, reason}.
  defp resolve_url_to_ip(url) do
    uri = URI.parse(url)

    case resolve_and_check(uri.host) do
      {:ok, ip_str} ->
        # Build the URL with the resolved IP, keeping all other components.
        # Wrap IPv6 addresses in brackets as required by RFC 2732.
        ip_host =
          if String.contains?(ip_str, ":") do
            "[#{ip_str}]"
          else
            ip_str
          end

        ip_uri = %{uri | host: ip_host}
        {:ok, URI.to_string(ip_uri)}

      {:blocked, reason} ->
        {:error, reason}

      {:error, reason} ->
        {:error, "DNS resolution failed: #{reason}"}
    end
  end

  defp do_get(url, headers) do
    url_charlist = String.to_charlist(url)

    headers_charlist =
      Enum.map(headers, fn {k, v} ->
        {String.to_charlist(k), String.to_charlist(v)}
      end)

    :httpc.request(
      :get,
      {url_charlist, headers_charlist},
      [timeout: @fetch_timeout_ms, autoredirect: false],
      [body_format: :binary, full_result: true, max_body: @max_content_bytes]
    )
  end

  defp upgrade_to_https(url) do
    case URI.parse(url) do
      %URI{scheme: "http"} = parsed ->
        URI.to_string(%{parsed | scheme: "https"})

      _ ->
        url
    end
  end

  defp resolve_relative_url(base, location) do
    if String.starts_with?(location, "http://") or
         String.starts_with?(location, "https://") do
      location
    else
      base_uri = URI.parse(base)

      URI.to_string(%URI{
        scheme: base_uri.scheme,
        host: base_uri.host,
        port: base_uri.port,
        path: location
      })
    end
  end

  defp permitted_redirect?(original_url, redirect_url) do
    orig = URI.parse(original_url)
    redir = URI.parse(redirect_url)

    cond do
      orig.scheme != redir.scheme -> false
      orig.port != redir.port -> false
      redir.userinfo != nil -> false
      true -> strip_www(orig.host) == strip_www(redir.host)
    end
  end

  defp strip_www(nil), do: nil

  defp strip_www(hostname) do
    if String.starts_with?(hostname, "www.") do
      String.slice(hostname, 4..-1//1)
    else
      hostname
    end
  end

  defp find_header(headers, name) do
    Enum.find_value(headers, fn {k, v} ->
      if String.downcase(to_string(k)) == name do
        to_string(v)
      end
    end)
  end

  defp redirect_status_text(301), do: "Moved Permanently"
  defp redirect_status_text(302), do: "Found"
  defp redirect_status_text(307), do: "Temporary Redirect"
  defp redirect_status_text(308), do: "Permanent Redirect"
  defp redirect_status_text(_), do: "Redirect"

  # ── HTML to text conversion ───────────────────────────────────────────────────
  #
  # A minimal HTML stripper.  For production use you would use a proper library
  # (e.g. Floki), but we keep this dependency-free for portability.

  defp process_content(content, _prompt) do
    # Content is already converted from HTML in fetch_url; just return it.
    content
  end

  defp html_to_text(html) do
    html
    # Remove <script> and <style> blocks with their content
    |> remove_tags_with_content("script")
    |> remove_tags_with_content("style")
    # Convert common block/semantic tags to newlines
    |> String.replace(~r/<\/?(?:p|div|section|article|header|footer|main|nav|h[1-6]|li|tr|blockquote)[^>]*>/i, "\n")
    # Convert <br> to newline
    |> String.replace(~r/<br\s*\/?>/i, "\n")
    # Convert links to markdown
    |> convert_links()
    # Strip remaining tags
    |> String.replace(~r/<[^>]+>/, "")
    # Decode common HTML entities
    |> decode_entities()
    # Normalise whitespace: collapse runs of spaces/tabs, keep newlines
    |> String.replace(~r/[ \t]+/, " ")
    |> String.replace(~r/\n{3,}/, "\n\n")
    |> String.trim()
  end

  defp remove_tags_with_content(html, tag) do
    Regex.replace(~r/<#{tag}[^>]*>.*?<\/#{tag}>/is, html, "")
  end

  defp convert_links(html) do
    Regex.replace(~r/<a[^>]+href="([^"]*)"[^>]*>(.*?)<\/a>/is, html, fn _, href, text ->
      stripped_text = String.replace(text, ~r/<[^>]+>/, "") |> String.trim()
      safe_href = sanitize_href(href)

      if stripped_text == "" do
        safe_href
      else
        "[#{stripped_text}](#{safe_href})"
      end
    end)
  end

  # Strip dangerous URI schemes from link hrefs before embedding them in
  # markdown output.  javascript: URIs are XSS vectors when the markdown is
  # rendered in a browser context.  data: URIs that are not images are also
  # stripped because they can carry arbitrary payloads (HTML, scripts, etc.).
  @safe_uri_schemes ~w[http https ftp ftps mailto tel]
  @safe_data_media_types ~w[image/png image/jpeg image/gif image/webp image/svg+xml]

  defp sanitize_href(href) do
    href = String.trim(href)
    lowered = String.downcase(href)

    cond do
      # Always drop javascript: URIs.
      String.starts_with?(lowered, "javascript:") ->
        "#"

      # Allow data: URIs only for safe image media types.
      String.starts_with?(lowered, "data:") ->
        media_type =
          href
          |> String.slice(5..-1//1)
          |> String.split([";", ","], parts: 2)
          |> List.first("")
          |> String.downcase()
          |> String.trim()

        if media_type in @safe_data_media_types do
          href
        else
          "#"
        end

      # Allow recognised safe schemes and relative/anchor links.
      Enum.any?(@safe_uri_schemes, &String.starts_with?(lowered, &1 <> ":")) ->
        href

      String.starts_with?(href, "/") or String.starts_with?(href, "#") or
          String.starts_with?(href, "?") ->
        href

      # Unknown/opaque scheme — drop it.
      String.contains?(href, ":") ->
        "#"

      # Relative link with no scheme.
      true ->
        href
    end
  end

  defp decode_entities(text) do
    text
    |> String.replace("&amp;", "&")
    |> String.replace("&lt;", "<")
    |> String.replace("&gt;", ">")
    |> String.replace("&quot;", "\"")
    |> String.replace("&#39;", "'")
    |> String.replace("&apos;", "'")
    |> String.replace("&nbsp;", " ")
    |> String.replace(~r/&#(\d+);/, fn _, n ->
      case Integer.parse(n) do
        {codepoint, ""} -> <<codepoint::utf8>>
        _ -> ""
      end
    end)
    |> String.replace(~r/&#x([0-9a-fA-F]+);/, fn _, hex ->
      case Integer.parse(hex, 16) do
        {codepoint, ""} -> <<codepoint::utf8>>
        _ -> ""
      end
    end)
  end
end
