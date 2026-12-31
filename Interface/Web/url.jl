# Web addresses: turning a link into a whole address from a page's address,
# telling whether text is a web address, and reading the name of its server
# and of its site.
#
#     resolve("https://example.com/a/b.html", "../c.png")   # "https://example.com/c.png"
#     isurl("https://example.com/api")                      # true
#     host("https://api.example.com:8443/v1")               # "api.example.com"
#     site_name("https://www.GitHub.com/jkroso")            # "github.com"
#
# And the address of a file of this computer, both ways. A path on Windows has
# a letter for its drive, and \ where an address has /.
#
#     file_url("/Users/sam/a b.html")                       # "file:///Users/sam/a%20b.html"
#     file_path("file:///C:/Users/sam/a%20b.html")          # "C:\\Users\\sam\\a b.html" on Windows

"The path `p` with each `.` and `..` of it worked out"
normal(p) = begin
  cut = findfirst(in("?#"), p)
  path, rest = cut === nothing ? (p, "") : (p[1:prevind(p, cut)], p[cut:end])
  out = String[]
  parts = split(path, '/')
  for (i, part) in enumerate(parts)
    part == "." ? (i == length(parts) && push!(out, "")) : part == ".." ? (length(out) > 1 && pop!(out); i == length(parts) && push!(out, "")) : push!(out, part)
  end
  join(out, '/') * rest
end

"The whole address that `url` means in a page or a sheet at the address `base`"
resolve(base::AbstractString, url::AbstractString) = begin
  url = String(strip(url))
  (isempty(base) || isempty(url) || occursin(r"^[a-zA-Z][a-zA-Z0-9+.-]*:", url)) && return url
  m = match(r"^([a-zA-Z][a-zA-Z0-9+.-]*:)(//[^/?#]*)?([^?#]*)(\?[^#]*)?", base)
  m === nothing && return url
  scheme, server, path, query = m[1], something(m[2], ""), m[3], something(m[4], "")
  startswith(url, "//") && return scheme * url
  startswith(url, '#') && return scheme * server * path * query * url
  startswith(url, '?') && return scheme * server * path * url
  startswith(url, '/') && return scheme * server * normal(url)
  dir = (i = findlast('/', path)) === nothing ? "/" : path[1:i]
  scheme * server * normal(dir * url)
end

"True when `to` is a web address"
isurl(to) = occursin(r"^https?://"i, strip(to))

"The name of the server in the web address `url`, like example.com"
host(url) = (m = match(r"^https?://(?:[^@/?#]*@)?([^/?#:]+|\[[^\]]*\])"i, strip(url)); m === nothing ? String(strip(url)) : String(m[1]))

"The name of the site of the address `url`, in small letters and with no www. at its start, like github.com, or \"\" when it has none"
site_name(url::AbstractString) = begin
  m = match(r"^[a-z][a-z0-9+.-]*://(?:[^/?#@]*@)?([^/?#:@]+)"i, url)
  m === nothing ? "" : String(replace(lowercase(m[1]), r"^www\." => ""))
end

"True when `text` is the whole path of a file: /Users/sam/a.html, or C:\\Users\\sam\\a.html on Windows"
iswhole(text::AbstractString; windows::Bool=Sys.iswindows()) =
  startswith(text, '/') || windows && occursin(r"^(?:[a-zA-Z]:[\\/]|\\\\[^\\])", text)

"The `file://` address of the file at the whole path `path`"
file_url(path::AbstractString; windows::Bool=Sys.iswindows()) = begin
  p = replace(windows ? replace(path, '\\' => '/') : path, '%' => "%25", ' ' => "%20", '#' => "%23", '?' => "%3F")
  # A folder of another computer, \\server\folder, has that computer's name where a web address has the site's
  windows && startswith(p, "//") ? "file:" * p : "file://" * (startswith(p, '/') ? "" : "/") * p
end

"The path of the file of this computer that the `file://` address `url` names, or nothing for any other address"
file_path(url::AbstractString; windows::Bool=Sys.iswindows()) = begin
  m = match(r"^file://([^/?#]*)(/[^?#]*)"i, url)
  m === nothing && return nothing
  here = isempty(m[1]) || lowercase(m[1]) == "localhost"
  here || windows || return nothing
  # %C3%A9 is the two bytes of one é
  p = replace(m[2], r"(?:%[0-9a-fA-F]{2})+" => codes -> String(hex2bytes(replace(codes, '%' => ""))))
  windows || return p
  (here ? "" : "\\\\" * m[1]) * replace(replace(p, r"^/(?=[a-zA-Z]:)" => ""), '/' => '\\')
end
