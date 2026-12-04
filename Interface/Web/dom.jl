# Reads a page of HTML into a tree, as a browser does.
#
#     doc = document("<p>Hi <b>there</b></p>")
#     doc.root            # the <html> element
#     doc.body            # the <body> element
#     doc.mode            # :standards, :limited or :quirks, from the page's doctype
#     doc.sheets          # the text of each <style> element, in the page's order. A <link> to a sheet is an @import of it.
#     doc.base            # the address that the page's <base> gives, which its other addresses are from, or ""
#
# An `Element` has a `tag` in lower case, its `attrs`, its `children` and its
# `parent`. A `Text` has its `text`, with each name like &amp; as its
# character.
#
# HTML that's written wrong is read as a browser reads it, as far as pages of
# email need: a <p> ends where a block starts, a <td> ends where the next
# starts, a row with no <tbody> gets one, and what's in a table but not in a
# cell goes before the table. Comments are left out. No script runs, so what's
# in a <noscript> is part of the page. In an <svg> or a <math>, a tag that ends
# with `/>` has nothing in it, as in XML.

@use "./entities" entities

abstract type Node end

mutable struct Element <: Node
  tag::String
  attrs::Dict{String,String}
  children::Vector{Node}
  parent::Union{Element,Nothing}
end

mutable struct Text <: Node
  text::String
  parent::Union{Element,Nothing}
end

Element(tag, attrs=Dict{String,String}()) = Element(tag, attrs, Node[], nothing)

struct Document
  root::Element
  body::Element
  mode::Symbol
  sheets::Vector{Tuple{String,String}}   # the text of each <style>, with what its `media` says
  base::String
end

"What `name` says in the tag of `e`, or `default`"
attr(e::Element, name, default="") = get(e.attrs, name, default)

push_child!(parent::Element, child::Node) = (child.parent = parent; push!(parent.children, child); child)

"Put `child` in `parent`, before its child `before`"
insert_child!(parent::Element, before::Node, child::Node) = begin
  i = something(findfirst(c -> c === before, parent.children), length(parent.children) + 1)
  child.parent = parent
  insert!(parent.children, i, child)
  child
end

"All the text in `n`"
text(n::Text) = n.text
text(e::Element) = join(text(c) for c in e.children)

# --- the tags and the text ----------------------------------------------------------------

struct Token
  kind::Symbol                 # :text, :open, :close, :comment or :doctype
  name::String                 # of a tag, in lower case
  attrs::Dict{String,String}
  text::String
  closed::Bool                 # the tag ends with `/>`
  order::Union{Nothing,Vector{String}}
end
Token(kind, name, attrs, text) = Token(kind, name, attrs, text, false, nothing)
Token(kind, name, attrs, text, closed) = Token(kind, name, attrs, text, closed, nothing)

const NO_ATTRS = Dict{String,String}()
iswhite(b::UInt8) = b == 0x20 || b == 0x09 || b == 0x0a || b == 0x0d || b == 0x0c

"""
What a tag says after its name, from byte `i` of `html`: each `name=value`,
with the names in lower case, where the tag ends, and whether it ends with `/>`.
"""
attributes(html, i, order::Union{Nothing,Vector{String}}=nothing) = begin
  attrs = Dict{String,String}()
  b = codeunits(html)
  n = length(b)
  slash = false
  while i <= n
    if iswhite(b[i])
      i += 1
    elseif b[i] == UInt8('/')
      slash = true
      i += 1
    elseif b[i] == UInt8('>')
      return (attrs, i + 1, slash)
    else
      slash = false
      j = i
      while j <= n && !iswhite(b[j]) && b[j] != UInt8('=') && b[j] != UInt8('>') && (b[j] != UInt8('/') || j == i)
        j += 1
      end
      if j == i   # an = with no name
        i += 1
        continue
      end
      name = lowercase(String(b[i:j-1]))
      i = j
      while i <= n && iswhite(b[i])
        i += 1
      end
      value = ""
      if i <= n && b[i] == UInt8('=')
        i += 1
        while i <= n && iswhite(b[i])
          i += 1
        end
        if i <= n && (b[i] == UInt8('"') || b[i] == UInt8('\''))
          j = something(findnext(==(b[i]), b, i + 1), n + 1)
          value = String(b[i+1:j-1])
          i = j + 1
        else
          j = i
          while j <= n && !iswhite(b[j]) && b[j] != UInt8('>')
            j += 1
          end
          value = String(b[i:j-1])
          i = j
        end
      end
      if !haskey(attrs, name)
        attrs[name] = entities(value)
        order !== nothing && push!(order, name)
      end
    end
  end
  (attrs, n + 1, false)
end

# What's in these is text as it's written: a < in it starts no tag
const RAW = ("script", "style", "title", "textarea", "xmp", "noembed", "noframes", "iframe")
const RAW_END = Dict(t => Regex("</$t\\b[^>]*>?", "i") for t in RAW)

"The tags and the runs of text of a page of HTML. Comments are kept when `comments=true`."
tokens(html::String; comments::Bool=false) = begin
  out = Token[]
  i, n = 1, ncodeunits(html)
  say(a, b) = a <= b && push!(out, Token(:text, "", NO_ATTRS, entities(SubString(html, a, thisind(html, b)))))
  while i <= n
    lt = findnext('<', html, i)
    lt === nothing && (say(i, n); break)
    say(i, lt - 1)
    rest = SubString(html, lt)
    if startswith(rest, "<!--")
      # `<!-->` and `<!--->` are whole comments
      close = startswith(rest, "<!-->") ? (lt+4:lt+4) : startswith(rest, "<!--->") ? (lt+5:lt+5) : findnext("-->", html, lt + 4)
      if comments
        body_stop = close === nothing ? n : (first(close) > lt + 4 ? prevind(html, first(close)) : lt + 3)
        data = body_stop >= lt + 4 ? html[lt+4:body_stop] : ""
        push!(out, Token(:comment, "", NO_ATTRS, data))
      end
      i = close === nothing ? n + 1 : last(close) + 1
    elseif startswith(rest, "<![CDATA[")
      # Text as it's written, in an SVG
      close = findnext("]]>", html, lt + 9)
      stop = close === nothing ? n + 1 : first(close)
      lt + 9 <= stop - 1 && push!(out, Token(:text, "", NO_ATTRS, html[lt+9:prevind(html, stop)]))
      i = close === nothing ? n + 1 : last(close) + 1
    elseif startswith(rest, "<!") || startswith(rest, "<?")
      gt = findnext('>', html, lt)
      stop = gt === nothing ? n : gt
      occursin(r"^<!doctype"i, rest) && push!(out, Token(:doctype, "", NO_ATTRS, html[lt:thisind(html, stop)]))
      i = stop + 1
    elseif (m = match(r"^</([A-Za-z][^\s/>]*)[^>]*>?", rest)) !== nothing
      push!(out, Token(:close, lowercase(m[1]), NO_ATTRS, ""))
      i = lt + ncodeunits(m.match)
    elseif (m = match(r"^<([A-Za-z][^\s/>]*)", rest)) !== nothing
      name = lowercase(m[1])
      ord = comments ? String[] : nothing
      attrs, i, closed = attributes(html, lt + ncodeunits(m.match), ord)
      push!(out, Token(:open, name, attrs, "", closed, ord !== nothing && length(ord) > 1 ? ord : nothing))
      if name in RAW && !closed
        close = findnext(RAW_END[name], html, min(i, n + 1))
        stop = close === nothing ? n + 1 : first(close)
        i <= stop - 1 && push!(out, Token(:text, "", NO_ATTRS, html[i:prevind(html, stop)]))
        push!(out, Token(:close, name, NO_ATTRS, ""))
        i = close === nothing ? n + 1 : nextind(html, last(close))
      end
    else
      push!(out, Token(:text, "", NO_ATTRS, "<"))
      i = lt + 1
    end
  end
  out
end

# --- the tree -----------------------------------------------------------------------------

const VOID = Set(["area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "param", "source", "track", "wbr"])
const HEAD = Set(["meta", "title", "style", "link", "base", "script"])
# A <p> that's open ends where one of these starts
const ENDS_P = Set(["address", "article", "aside", "blockquote", "center", "details", "dialog", "dir", "div", "dl", "fieldset", "figcaption",
                    "figure", "footer", "form", "h1", "h2", "h3", "h4", "h5", "h6", "header", "hgroup", "hr", "main", "menu", "nav", "ol",
                    "p", "pre", "section", "summary", "table", "ul", "li", "dd", "dt"])
const HEADINGS = Set(["h1", "h2", "h3", "h4", "h5", "h6"])
const TABLE_PARTS = Set(["caption", "colgroup", "col", "tbody", "thead", "tfoot", "tr", "td", "th"])
const GROUPS = Set(["tbody", "thead", "tfoot"])
# An end tag doesn't end an element outside one of these
const SCOPE = Set(["table", "td", "th", "caption", "html"])
const SCOPE_LI = union(SCOPE, ("ul", "ol"))
const SCOPE_DL = union(SCOPE, ("dl",))

"""
How a browser lays the page out, which its doctype says: `:standards` for a
page of today, `:quirks` for a page with no doctype or a very old one, and
`:limited` for one that says it's Transitional, where a cell that holds only a
picture is as tall as the picture.
"""
mode(doctype::AbstractString) = begin
  d = lowercase(doctype)
  occursin("public", d) || return occursin(r"^<!doctype\s+html\s*>?$", d) || occursin("system", d) ? :standards : :quirks
  occursin(r"xhtml 1\.0 (transitional|frameset)", d) && return :limited
  occursin(r"html 4\.01 (transitional|frameset)", d) && return occursin(r"\"[^\"]*\"\s+\"[^\"]*\"|'[^']*'\s+'[^']*'", d) ? :limited : :quirks
  occursin(r"html 4\.0 (transitional|frameset)|html 3\.2|html 2\.0|//dtd html//", d) && return :quirks
  :standards
end

"The tree of a page of HTML"
document(html::AbstractString; comments::Bool=false) = begin
  root = Element("html")
  head = body = nothing
  stack = Element[root]
  doctype = nothing
  top() = stack[end]
  open_in(tag) = findlast(e -> e.tag == tag, stack)
  # The innermost open element with one of `tags`, that an end tag or a new element can end: none outside the table or the cell that it's in
  scoped(tags; stop=SCOPE) = begin
    for i in length(stack):-1:1
      stack[i].tag in tags && return i
      stack[i].tag in stop && return nothing
    end
    nothing
  end
  close_to!(i) = resize!(stack, i - 1)
  in_table() = begin   # true when what comes next would be right inside a table, a group of rows or a row
    t = top().tag
    t == "table" || t in GROUPS || t == "tr"
  end
  ensure_body!() = begin
    body === nothing || return body
    head !== nothing && (i = open_in("head")) !== nothing && close_to!(i)
    body = push_child!(root, Element("body"))
    push!(stack, body)
    body
  end
  # Put `node` where the page has got to. In a table but not in a cell, it goes before the table.
  place!(node) = begin
    if in_table()
      i = open_in("table")
      table = stack[i]
      table.parent === nothing ? push_child!(top(), node) : insert_child!(table.parent, table, node)
    else
      push_child!(top(), node)
    end
  end
  for t in tokens(String(html); comments)
    if t.kind == :doctype
      doctype === nothing && body === nothing && head === nothing && (doctype = t.text)
    elseif t.kind == :comment
      push_child!(top(), Element("#comment", Dict("data" => t.text)))
    elseif t.kind == :text
      blank = all(isspace, t.text)
      if body === nothing
        blank && continue
        top().tag in RAW || ensure_body!()
      end
      # Spaces between the parts of a table mean nothing
      in_table() && blank && continue
      place!(Text(t.text, nothing))
    elseif t.kind == :open
      name = t.name
      if name == "html"
        foreach(((k, v),) -> get!(root.attrs, k, v), t.attrs)
        continue
      elseif name == "head"
        if head === nothing && body === nothing
          head = push_child!(root, Element("head", t.attrs))
          push!(stack, head)
        end
        continue
      elseif name == "body"
        if body === nothing
          ensure_body!()
          merge!(body.attrs, t.attrs)
        else
          foreach(((k, v),) -> get!(body.attrs, k, v), t.attrs)
        end
        continue
      end
      if body === nothing
        if name in HEAD
          if head === nothing
            head = push_child!(root, Element("head"))
            push!(stack, head)
          end
        else
          ensure_body!()
        end
      end
      # What an element ends by starting
      if name in ENDS_P && (i = scoped(("p",))) !== nothing && !(name == "table" && doctype === nothing)
        close_to!(i)
      end
      if name == "li"
        (i = scoped(("li",); stop=SCOPE_LI)) !== nothing && close_to!(i)
      elseif name in ("dd", "dt")
        (i = scoped(("dd", "dt"); stop=SCOPE_DL)) !== nothing && close_to!(i)
      elseif name in HEADINGS && top().tag in HEADINGS
        pop!(stack)
      elseif name == "option"
        top().tag == "option" && pop!(stack)
      elseif name == "a"
        (i = scoped(("a",))) !== nothing && close_to!(i)
      elseif name in TABLE_PARTS
        table = open_in("table")
        # A part of a table that's in no table is nothing: its content stays
        table === nothing && continue
        inner = findlast(e -> e.tag in ("td", "th", "caption"), stack)
        cell = inner !== nothing && inner > table
        if name in ("td", "th")
          if cell
            close_to!(inner)
          else
            while !(top().tag in ("tr", "table") || top().tag in GROUPS) pop!(stack) end
          end
          top().tag == "table" && push!(stack, push_child!(top(), Element("tbody")))
          top().tag in GROUPS && push!(stack, push_child!(top(), Element("tr")))
        elseif name == "tr"
          cell && close_to!(inner)
          while !(top().tag == "table" || top().tag in GROUPS) pop!(stack) end
          top().tag == "table" && push!(stack, push_child!(top(), Element("tbody")))
        elseif !(name == "col" && top().tag == "colgroup")
          close_to!(table + 1)
        end
      end
      e = Element(name, t.attrs)
      t.order !== nothing && (ATTR_ORDER[e] = t.order)
      # A part of a table goes where the table has got to. Anything else that's not in a cell goes before the table.
      name in TABLE_PARTS ? push_child!(top(), e) : place!(e)
      # In an SVG, a tag that ends with `/>` has nothing in it
      name in VOID || (t.closed && (name in ("svg", "math") || any(x -> x.tag in ("svg", "math"), stack))) || push!(stack, e)
    else # :close
      name = t.name
      name in ("html", "body") && continue
      if name == "head"
        (i = open_in("head")) !== nothing && close_to!(i)
      elseif name == "br"
        body === nothing && ensure_body!()
        place!(Element("br"))
      elseif name == "p" && scoped(("p",)) === nothing
        body === nothing && ensure_body!()
        place!(Element("p"))
      elseif name in HEADINGS
        (i = scoped(HEADINGS)) !== nothing && close_to!(i)
      elseif name in TABLE_PARTS || name == "table"
        # The end of a part of a table ends what's open in it, and nothing outside the table
        table = open_in("table")
        i = findlast(e -> e.tag == name, stack)
        i !== nothing && table !== nothing && i >= table && close_to!(i)
      else
        i = scoped((name,))
        # The end of an element that isn't open is nothing. It never ends the page's body.
        i !== nothing && stack[i] !== body && stack[i] !== root && close_to!(i)
      end
    end
  end
  body === nothing && (body = push_child!(root, Element("body")))
  Document(root, body, doctype === nothing ? :quirks : mode(doctype))
end

"""
The document of the tree under `root`, as the tree is now: its sheets and its
base are found in it. A tree that has changed since it was read, as a script
changes it, gets its document again with this.
"""
Document(root::Element, body::Element, mode::Symbol) = begin
  sheets = Tuple{String,String}[]
  base = ""
  # Single DOM walk collecting candidate stylesheet elements and <base>, instead of walking the whole tree twice.
  candidates = Tuple{Element,String,Bool}[]   # (element, stripped title, is_style)
  walk(root) do e
    if e.tag == "style"
      push!(candidates, (e, String(strip(attr(e, "title"))), true))
    elseif e.tag == "link" && occursin(r"\bstylesheet\b"i, attr(e, "rel")) && !isempty(strip(attr(e, "href")))
      push!(candidates, (e, String(strip(attr(e, "title"))), false))
    elseif e.tag == "base" && isempty(base)
      base = String(strip(attr(e, "href")))
    end
  end
  # Sheets with a title are a set that the reader can choose. The page's own choice is the set of its first <style> that has a
  # title, as in WebKit, where a <style> is read before any sheet that's fetched. With none, it's the set of its first <link>.
  chosen = ""
  for (e, title, is_style) in candidates
    if is_style && !isempty(title)
      chosen = title
      break
    end
  end
  if isempty(chosen)
    for (e, title, is_style) in candidates
      if !is_style && !isempty(title) && !occursin(r"\balternate\b"i, attr(e, "rel"))
        chosen = title
        break
      end
    end
  end
  for (e, title, is_style) in candidates
    if is_style
      (isempty(title) || title == chosen) && push!(sheets, (text(e), attr(e, "media")))
    else
      # A sheet that the page names is read as the sheet says to read another
      (isempty(title) ? !occursin(r"\balternate\b"i, attr(e, "rel")) : title == chosen) &&
        push!(sheets, ("@import url(\"" * replace(strip(attr(e, "href")), '"' => "%22") * "\");", attr(e, "media")))
    end
  end
  Document(root, body, mode, sheets, base)
end

"Call `f` with each element of the tree under `e`, and with `e`, in the page's order"
walk(f, e::Element) = begin
  f(e)
  for c in e.children
    c isa Element && walk(f, c)
  end
end

# Shadow DOM trees: kept in side tables so `Element`'s struct layout stays unchanged.
# `SHADOW_HOSTS` stores a `WeakRef` to the host so `SHADOWS` and `SHADOW_HOSTS` never form an uncollectable WeakKeyDict cycle.
const SHADOWS = WeakKeyDict{Element,Element}()       # host element => shadow root (#fragment)
const SHADOW_HOSTS = WeakKeyDict{Element,WeakRef}()  # shadow root (#fragment) => WeakRef(host element)
const SHADOW_ADOPTED = WeakKeyDict{Element,String}() # shadow root (#fragment) => adopted stylesheets CSS
const ATTR_ORDER = WeakKeyDict{Element,Vector{String}}() # element => HTML source attribute order

attr_order(e::Element) = isempty(ATTR_ORDER) ? nothing : get(ATTR_ORDER, e, nothing)

shadow(e::Element) = isempty(SHADOWS) ? nothing : get(SHADOWS, e, nothing)
shadow_host(r::Element) = begin
  isempty(SHADOW_HOSTS) && return nothing
  wr = get(SHADOW_HOSTS, r, nothing)
  wr === nothing && return nothing
  v = wr.value
  v isa Element ? v : nothing
end
set_shadow!(host::Element, root::Element) = (SHADOWS[host] = root; SHADOW_HOSTS[root] = WeakRef(host); root)
shadow_adopted(r::Element) = isempty(SHADOW_ADOPTED) ? "" : get(SHADOW_ADOPTED, r, "")
set_shadow_adopted!(r::Element, css::AbstractString) = (isempty(css) ? delete!(SHADOW_ADOPTED, r) : (SHADOW_ADOPTED[r] = String(css)); r)

"The shadow host enclosing `e`, or nothing when `e` is in the light DOM"
function enclosing_shadow_host(e::Element)
  isempty(SHADOW_HOSTS) && return nothing
  n = e
  while n.parent !== nothing
    n = n.parent
  end
  shadow_host(n)
end
