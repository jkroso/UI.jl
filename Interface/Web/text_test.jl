# Tests for how the web engine measures text and draws a variable font. They
# run on each system. Run them with `julia --project=. Interface/Web/text_test.jl`.
# UI_VARIABLE_FONT names a font with axes of weight and width, for a system that
# has none of its own.

@use Test: @test, @testset
@use Skia
@use "./main" => Web
@use "./text" => Text

const SANS = Sys.iswindows() ? "Arial" : Sys.isapple() ? "Helvetica" : "Liberation Sans"
places = Sys.isapple() || Text.HarfBuzz.open!()
places || @info "No HarfBuzz here, so each letter is as wide as it is alone"

@testset "letters beside each other" begin
  f = Text.font([SANS], 40)
  alone = Text.widths(f, "AVA")
  if places
    beside = Text.advances(f, "AVA")
    @test length(beside) == 3 && beside[1] < alone[1] - 1 && abs(beside[3] - alone[3]) < 0.05
    @test Text.advances(f, collect("AVA")) == beside
  end
  @test Text.advances(f, "a\tb") ≈ Text.advances(f, "a b")
  @test Text.advances(f, "nnn") ≈ Text.widths(f, "nnn") atol=0.05
  # What can't be measured together still has a width for each letter
  for s in ("سلام", "a😀b", "e\u0301x", "日本", String(UInt8[0x61, 0xff]))
    @test length(Text.advances(f, s)) == length(s) && all(>=(0), Text.advances(f, s))
  end
  @test Text.advances(f, "") == Float64[]
  # A page is laid out with them
  p = Web.page("""<!DOCTYPE html><body style="margin:0"><span style="font:40px '$SANS';display:inline-block">AVAVAVAV</span></body>"""; wide=800)
  drawn = only([i for i in p.list.items if i isa Web.Paint.Glyphs])
  places && @test drawn.w < sum(Text.widths(f, "AVAVAVAV")) - 5
end

@testset "a name that most pages use has a font, or one like it" begin
  plain, serif, code = (Text.family([name]) for name in ("sans-serif", "serif", "monospace"))
  @test allunique([plain, serif, code])
  for name in ("Helvetica", "Arial")
    @test Text.family([name]) != serif && Text.family([name, "serif"]) == Text.family([name])
  end
  @test Text.family(["Courier New", "serif"]) != serif
  @test Text.family(["No Such Font", "monospace"]) == code
  @test Text.family(["No Such Font"]) == Text.family(String[]) == serif
end

const VARIABLE = first([filter(isfile, [get(ENV, "UI_VARIABLE_FONT", ""), "/System/Library/Fonts/SFNS.ttf", "C:\\Windows\\Fonts\\bahnschrift.ttf"]); ""])
isempty(VARIABLE) && @info "No variable font here, so its test didn't run"
places && !isempty(VARIABLE) && @testset "a variable font has the weight and the width that the page asks for" begin
  bytes = read(VARIABLE)
  wide(css; face="font-weight: 100 900; font-stretch: 50% 150%") = begin
    p = Web.page("""<!DOCTYPE html><style>@font-face { font-family: V; src: url(v.ttf); $face } span { font: 40px V; display: inline-block }</style>
      <body style="margin:0"><span style="$css">Handgloves</span></body>"""; wide=800, base="https://t.test/", load=src -> src == "https://t.test/v.ttf" ? bytes : nothing)
    only([i for i in p.list.items if i isa Web.Paint.Glyphs])
  end
  normal = wide("")
  @test startswith(normal.font.family, "web:")
  @test wide("font-stretch: 80%").w < normal.w - 10
  # The letters of a heavy weight are wider in most fonts. Those of Bahnschrift, which comes with Windows, aren't.
  heavier = endswith(VARIABLE, "bahnschrift.ttf") ? (>=) : (>)
  @test heavier(wide("font-weight: 700").w, normal.w)
  weight(g) = Dict(Text.HarfBuzz.position(Ptr{Cvoid}(g.font.face)))[Text.WGHT]
  Sys.isapple() || @test weight(normal) == 400 && weight(wide("font-weight: 700")) == 700 && weight(wide("font-weight: 650")) == 650
  # What's drawn is as wide as what's measured
  narrow = wide("font-stretch: 80%")
  @test sum(Text.widths(narrow.font, "Handgloves")) ≈ narrow.w atol=(Sys.isapple() ? 30 : 3)     # the Mac's own font has more room between its letters than Skia says
  @test narrow.font.face != normal.font.face && Skia.sk_typeface_get_units_per_em(narrow.font.face) > 0
  @test wide("font-stretch: 80%"; face="font-weight: 100 900").w ≈ normal.w
  # The same face is used again, and it's there after others are made
  @test wide("font-stretch: 80%").font.face == narrow.font.face
  for w in 100:20:900; wide("font-weight: $w") end
  GC.gc()
  @test heavier(wide("font-weight: 900").w, wide("font-weight: 400").w)
end
