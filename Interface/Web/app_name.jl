# The name of the app that shows the pages. A page's scripts read it in
# `navigator.userAgent`, and the files that are kept from the web are in the
# app's own folder of caches, `~/Library/Caches/<name>/web`.
#
# An app gives its name in the `__init__` of one of its files, since a built app
# and a compiled file both forget what was set when they were made:
#
#     @use "github.com/jkroso/UI.jl/Interface/Web/app_name" APP
#     __init__() = (APP[] = "Ladder"; nothing)

const APP = Ref("UI.jl")
