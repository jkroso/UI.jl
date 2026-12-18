@use Test: @test
@use "github.com/jkroso/Font.jl/units" px
@use "github.com/jkroso/MiniFB.jl" Window
@use "github.com/jkroso/Prospects.jl" @def
@use "../abstract" SemanticUI describe light dark
@use "../Geometric"...
@use "../draw" frame rect
@use "./RadioGroup" RadioGroup EDGE thumb thumb_text
@use "./Slider" KNOB

@def mutable struct Bar <: SemanticUI end
describe(b::Bar) = Row(width(500px), height(80px), child_gap=8px, b.children...)

let usual = RadioGroup(labels=["One", "Two"]), big = RadioGroup(labels=["One", "Two"], choice_h=34px, choice_x=20px, bar_pad=4px),
    w = Window(Bar(usual, big), size=(500px, 80px))
  frame(w)
  # A bar is as high as a choice, the gap round it and the line round that
  @test rect(usual).height == 26px + 2 * 2px + 2EDGE
  @test rect(big).height == 34px + 2 * 4px + 2EDGE
  # More room on each side of the labels makes the bar wider
  @test rect(big).width - rect(usual).width == 2 * 2 * (20px - 14px) + (4px - 2px) + 2 * (4px - 2px)
end

# On a dark page the picked choice is light, as a slider's knob is, and its label is dark
@test thumb(dark) == KNOB && thumb_text(dark) == dark.surface
@test thumb(light) == light.surface && thumb_text(light) == light.text
