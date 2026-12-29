@use Test: @test
@use "github.com/jkroso/Prospects.jl" @def
@use "./abstract" SemanticUI GeometricUI describe describe_children integrate detach! mixin! add_child!
@use "./Geometric" Box Row Column Text width height background radius px

@def mutable struct TestRoot <: SemanticUI end
@def mutable struct TestChild <: SemanticUI end
@def mutable struct TestState <: SemanticUI
  label::String = ""
end

describe_children(::TestRoot) = [TestChild()]
describe(::TestChild) = Box(width(10px), height(10px))
integrate(::TestChild) = :child

const root = TestRoot()
const child = root.firstchild

@test child isa TestChild
@test child.parent === root
@test root.firstchild === child

const geo = convert(GeometricUI, child)
@test geo isa Box
@test geo isa GeometricUI
@test geo.width.preferred == 10px
@test geo.height.preferred == 10px
@test geo.from === child

const parent = Box(width(20px), height(20px), child)
@test parent.firstchild isa GeometricUI
@test parent.firstchild.from === child
@test parent.firstchild.parent === parent
@test integrate(child) == :child

const state = TestState(TestChild(); label="ready")
@test state.label == "ready"
@test state.firstchild isa TestChild
@test state.firstchild.parent === state

const detached = detach!(state.firstchild)
@test detached.parent === nothing
@test state.firstchild === nothing

# Several styles mixed in at once all go to the node
let row = Row()
  mixin!(row, background("red"), radius(4px))
  @test row.radius.tl == 4px
end

# A style goes into its field with no work done at run time to find which field
# that is. Worked out from the style's type name each time, it made about 1 KB
# of strings for each style, and the styles of a page took a sixth of a frame.
let row = Row()
  put(row, style) = mixin!(row, style)
  for style in (background("red"), radius(3px), width(100px))
    put(row, style)
    @test @allocated(put(row, style)) == 0
  end
end

# A container notes the child that was added last, so that the next one goes after it without a walk past
# the others. A child that has left, or a list that was replaced, must not leave a wrong note behind.
let texts(box) = [t.content for t in box.children], box = Column(Text("a"), Text("b"), Text("c")), other = Column()
  detach!(box.children[3])
  @test box.newest === box.children[2]
  add_child!(box, Text("d"))
  @test texts(box) == ["a", "b", "d"]
  detach!(box.children[1])
  add_child!(box, Text("e"))
  @test texts(box) == ["b", "d", "e"]
  moved = detach!(box.children[3])
  add_child!(other, moved)
  add_child!(box, Text("f")); add_child!(other, Text("g"))
  @test texts(box) == ["b", "d", "f"] && texts(other) == ["e", "g"]
  @test box.children[3].prevsibling === box.children[2] && box.lastchild === box.children[3]
  box.firstchild = Text("new")
  add_child!(box, Text("h"))
  @test texts(box) == ["new", "h"]
end
