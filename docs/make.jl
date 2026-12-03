using Appose
using Documenter

DocMeta.setdocmeta!(Appose, :DocTestSetup, :(using Appose); recursive=true)

makedocs(;
    modules=[Appose],
    authors="Mark Kittisopikul <markkitt@gmail.com> and contributors",
    sitename="Appose.jl",
    format=Documenter.HTML(;
        canonical="https://apposed.github.io/Appose.jl",
        edit_link="main",
        assets=String[],
        size_threshold_warn=150 * 2^10, # the API page is one long reference
    ),
    pages=[
        "Home" => "index.md",
        "Guide" => "guide.md",
        "Worker protocol" => "protocol.md",
        "API reference" => "api.md",
    ],
)

deploydocs(;
    repo="github.com/apposed/Appose.jl",
    devbranch="main",
    push_preview=true, # pull requests get a preview at /previews/PR<number>
)
