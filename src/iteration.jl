"""
    arrays(f::ROOTFile, treename)

Reads all branches from a tree.
"""
function arrays(f::ROOTFile, treename)
    names = getbranchnamesrecursive(f[treename])
    res = Vector{Vector}(undef, length(names))
    Threads.@threads for i in eachindex(names)
        res[i] = array(f, "$treename/$(names[i])")
    end
    return res
end

"""
    array(f::ROOTFile, path; raw=false)

Reads an array from a branch. Set `raw=true` to return raw data and correct offsets.
"""
function array(f::ROOTFile, path::AbstractString; raw=false)
    return array(f::ROOTFile, f[path]; raw=raw)
end

function array(f::ROOTFile, tree::TTree; raw=false)
    error(
        "$(tree.fName) is a TTree (not a branch). " *
        "To read all branches use `LazyTree(f, \"$(tree.fName)\")` or `arrays(f, \"$(tree.fName)\")`. " *
        "To read a single branch use `array(f, \"$(tree.fName)/branchname\")`."
    )
end

function array(f::ROOTFile, branch; raw=false)
    ismissing(branch) && throw(KeyError("No branch found (branch is missing)"))
    (!raw && length(branch.fLeaves.elements) > 1) && error(
        "Branches with multiple leaves are not supported yet. Try reading with `array(...; raw=true)`.",
    )

    rawdata, rawoffsets = readbranchraw(f, branch)
    if raw
        return rawdata, rawoffsets
    end
    T, J = auto_T_JaggT(f, branch; customstructs=f.customstructs)
    return interped_data(rawdata, rawoffsets, T, J)
end

"""
    basketarray(f::ROOTFile, path::AbstractString, ith)
    basketarray(f::ROOTFile, branch::Union{TBranch, TBranchElement}, ith)
    basketarray(lb::LazyBranch, ith)

Reads actual data from ith basket of a branch. This function first calls [`readbasket`](@ref)
to obtain raw bytes and offsets of a basket, then calls [`auto_T_JaggT`](@ref) followed
by [`interped_data`](@ref) to translate raw bytes into actual data.
"""
function basketarray(f::ROOTFile, path::AbstractString,
                     ithbasket::Union{Integer, AbstractVector{<:Integer}})
    branch = f[path]
    ismissing(branch) && throw(KeyError("no branch found at '$path'"))
    return basketarray(f, branch, ithbasket)
end

function rawbasketarray(f::ROOTFile, branch, ithbasket::Integer)
    length(branch.fLeaves.elements) > 1 && error(
        "Branches with multiple leaves are not supported yet. Try reading with `array(...; raw=true)`.",
    )

    if ithbasket != -1
        rawdata, rawoffsets = readbasket(f, branch, ithbasket)
    else
        # embedded (recovered) basket: stored at fBaskets[fWriteBasket] (0-indexed)
        recovered_basket = branch.fBaskets.elements[branch.fWriteBasket + 1]
        rawdata, rawoffsets = recovered_basket.data, recovered_basket.offsets
    end
    return rawdata, rawoffsets
end

function basketarray(f::ROOTFile, branch,
                     ithbasket::Union{Integer, AbstractVector{<:Integer}})
    T, J = auto_T_JaggT(f, branch; customstructs=f.customstructs)
    return _basketarray(f, branch, ithbasket, T, J)
end
function _basketarray(f::ROOTFile, branch, ithbasket::AbstractVector{<:Integer}, T, J)
    tuples = [rawbasketarray(f, branch, i) for i in ithbasket]
    rawdata = reduce(vcat, first.(tuples))
    # Each basket's offsets are relative to the start of its own data (first
    # offset 0, last offset == content size), so when concatenating baskets we
    # must shift every subsequent basket's offsets by the accumulated data size
    # (same re-basing as `readbranchraw`).
    if all(t -> isempty(t[2]), tuples)
        rawoffsets = Int32[]
    else
        rawoffsets = Int32[0]
        position = Int32(0)
        for (data, offsets) in tuples
            append!(rawoffsets, (@view offsets[2:end]) .+ position)
            position += Int32(length(data))
        end
    end
    return interped_data(rawdata, rawoffsets, T, J)
end
function _basketarray(f::ROOTFile, branch, ithbasket::Integer, T, J)
    rawdata, rawoffsets = rawbasketarray(f, branch, ithbasket)
    return interped_data(rawdata, rawoffsets, T, J)
end

"""
    basketarray_iter(f::ROOTFile, branch::Union{TBranch, TBranchElement})
    basketarray_iter(lb::LazyBranch)

Returns a `Base.Generator` yielding the output of `basketarray()` for all baskets.
"""
function basketarray_iter(f::ROOTFile, branch)
    return (basketarray(f, branch, i) for i in _basket_addresses(branch))
end
# the basket addresses `rawbasketarray` understands: the on-disk baskets by
# index, plus `-1` for the embedded basket (if the branch has one)
function _basket_addresses(branch)
    nb = numbaskets(branch)
    addrs = collect(1:nb)
    length(_basket_boundaries(branch)) > nb + 1 && push!(addrs, -1)
    return addrs
end

"""
    _BufferSlot{B}

One thread's cache of a lazy branch/field: the decoded data of one basket (or
RNTuple cluster) together with the entry range it covers. Slots are immutable and
published through an atomic field of [`_SlotBox`](@ref), so the hot read path
(`getindex` of an entry that is already cached) takes no lock: a reader either sees
a complete slot or the previous one, never a half-updated pair of buffer and range.
"""
struct _BufferSlot{B}
    range::UnitRange{Int64}
    buffer::B
end

"""
    _SlotBox{B}

Mutable holder of one thread's [`_BufferSlot`](@ref) (or `nothing` before the
first read). The slot is an atomic field: refills store it with release
semantics and readers load it with acquire semantics.
"""
mutable struct _SlotBox{B}
    @atomic slot::Union{Nothing, _BufferSlot{B}}
    # explicit constructor: the default `_SlotBox(::Union{Nothing, _BufferSlot{B}})`
    # would leave `B` unbound for `nothing`
    _SlotBox{B}() where {B} = new{B}(nothing)
end
@inline _load_slot(box::_SlotBox) = @atomic :acquire box.slot
@inline _store_slot!(box::_SlotBox{B}, slot::_BufferSlot{B}) where {B} = (@atomic :release box.slot = slot)

# function barrior to make getting individual index faster
# TODO upstream some types into parametric types for Branch/BranchElement
"""
    LazyBranch(f::ROOTFile, branch)

Construct an accessor for a given branch such that `BA[idx]` and or `BA[1:20]` is
type-stable. And memory footprint is a single basket (<1MB usually). You can also
iterate or map over it. If you want a concrete `Vector`, simply `collect()` the
LazyBranch.

# Example
```julia
julia> rf = ROOTFile("./test/samples/tree_with_large_array.root");

julia> b = rf["t1/int32_array"];

julia> ab = UnROOT.LazyBranch(rf, b);

julia> for entry in ab
           @show entry
           break
       end
entry = 0

julia> ab[begin:end]
0
1
...
```
"""
mutable struct LazyBranch{T,J,B} <: AbstractVector{T}
    f::ROOTFile
    b::Union{TBranch,TBranchElement}
    L::Int64
    # entry boundaries of the baskets, see `_basket_boundaries`; basket `i`
    # covers entries `fEntry[i]+1:fEntry[i+1]`
    fEntry::Vector{Int64}
    # number of baskets stored on disk; a basket index beyond this refers to
    # the embedded (recovered) basket
    nbaskets::Int
    # the (type, jaggedness) pair `interped_data` needs for a basket of this
    # branch, as determined once by `auto_T_JaggT`
    interp_T::Type
    interp_J::Type
    # per-thread cache of the last basket read, see `_BufferSlot`; the locks
    # only serialize the (slow) refill of a slot
    slots::Vector{_SlotBox{B}}
    thread_locks::Vector{ReentrantLock}

    function LazyBranch(f::ROOTFile, b::Union{TBranch,TBranchElement})
        T, J = auto_T_JaggT(f, b; customstructs=f.customstructs)
        interp_T, interp_J = T, J
        T = (T === Vector{Bool} ? BitVector : T)
        _buffer = T[]
        if J != Nojagg
            # if branch is jagged, fix the buffer and eltype according to what
            # VectorOfVectors would return in `getindex`
            _buffer = isbitstype(T) ? VectorOfVectors(T[], Int32[1]) : VectorOfVectors(T(), Int32[1])
            T = SubArray{eltype(T), 1, T, Tuple{UnitRange{Int64}}, true}
        end
        Nthreads = _maxthreadid()
        B = typeof(_buffer)
        return new{T,J,B}(f, b, length(b),
                          _basket_boundaries(b),
                          numbaskets(b),
                          interp_T, interp_J,
                          [_SlotBox{B}() for _ in 1:Nthreads],
                          [ReentrantLock() for _ in 1:Nthreads])
    end
end
function LazyBranch(f::ROOTFile, s::AbstractString)
    b = f[s]
    ismissing(b) && throw(KeyError("no branch found at '$s'"))
    return LazyBranch(f, b)
end
LazyBranch(::ROOTFile, ::Missing) = throw(KeyError("no branch found (the branch lookup returned `missing`)"))
# the interpretation was determined when the LazyBranch was built, so the
# streamer lookup in `auto_T_JaggT` is skipped for every basket
basketarray(lb::LazyBranch, ithbasket) = _basketarray(lb.f, lb.b, ithbasket, lb.interp_T, lb.interp_J)
basketarray_iter(lb::LazyBranch) = (basketarray(lb, i) for i in _basket_addresses(lb.b))

function Base.hash(lb::LazyBranch, h::UInt)
    # delegate to the TBranch/TBranchElement hash (file name, branch name,
    # entry count): plain TBranch has no fClassName, and mutable read-state
    # (buffer_range) must not enter the hash because `==` compares contents
    h = hash(lb.f, h)
    h = hash(lb.b, h)
    return hash(lb.L, h)
end
Base.size(ba::LazyBranch) = (ba.L,)
Base.length(ba::LazyBranch) = ba.L
Base.firstindex(ba::LazyBranch) = 1
Base.lastindex(ba::LazyBranch) = ba.L
Base.eltype(ba::LazyBranch{T,J,B}) where {T,J,B} = T


function Base.show(io::IO, lb::LazyBranch)
    summary(io, lb)
    println(io, ":")
    println(io, "  File: $(lb.f.filename)")
    println(io, "  Branch: $(lb.b.fName)")
    println(io, "  Description: $(lb.b.fTitle)")
    println(io, "  NumEntry: $(lb.L)")
    print(io, "  Entry Type: $(eltype(lb))")
    nothing
end

"""
    Base.getindex(ba::LazyBranch{T, J}, idx::Integer) where {T, J}

Get the `idx`-th element of a `LazyBranch`, starting at `1`. If `idx` is
within the range of the calling thread's cached basket, it is returned from that
buffer without taking a lock. Otherwise the correct basket is fetched by calling
[`basketarray`](@ref) and becomes the thread's cached basket.
"""
function Base.getindex(ba::LazyBranch{T,J,B}, idx::Integer) where {T,J,B}
    # deliberately bounds-checked: `maxthreadid()` can grow after construction
    # (adopted threads), and an out-of-range `tid` must not corrupt memory
    tid = Threads.threadid()
    slot = _load_slot(ba.slots[tid])
    if slot === nothing || idx ∉ slot.range
        slot = _refill_slot!(ba, tid, idx)
    end
    return @inbounds slot.buffer[idx - first(slot.range) + 1]
end

# the (1-based) basket holding the (1-based) entry `idx`
_basket_index(ba::LazyBranch, idx::Integer) = searchsortedlast(ba.fEntry, idx - 1)
# basket indices beyond the on-disk baskets address the embedded basket, which
# `rawbasketarray` reads for the magic index -1
_basket_address(ba::LazyBranch, ib::Integer) = ib > ba.nbaskets ? -1 : ib

# read the basket holding `idx` into the slot of thread `tid` and return it.
# The lock only prevents two tasks that share a thread id from reading the same
# basket at the same time.
@noinline function _refill_slot!(ba::LazyBranch{T,J,B}, tid::Int, idx::Integer) where {T,J,B}
    ib = _basket_index(ba, idx)
    (1 <= ib < length(ba.fEntry)) || throw(BoundsError(ba, idx))
    Base.@lock ba.thread_locks[tid] begin
        br = (ba.fEntry[ib] + 1)::Int:(ba.fEntry[ib + 1])::Int
        slot = _BufferSlot{B}(br, basketarray(ba, _basket_address(ba, ib)))
        _store_slot!(ba.slots[tid], slot)
        return slot
    end
end

Base.IndexStyle(::Type{<:LazyBranch}) = IndexLinear()

function Base.iterate(ba::LazyBranch{T,J,B}, idx=1) where {T,J,B}
    idx > ba.L && return nothing
    return (ba[idx], idx + 1)
end

struct LazyEvent{T} <: Tables.AbstractRow
    tree::T
    idx::Int64
end
Base.propertynames(lt::LazyEvent) = propertynames(getfield(lt, :tree))
Tables.columnnames(row::LazyEvent) = propertynames(row)

Tables.getcolumn(row::LazyEvent, i::Int) = Tables.getcolumn(getfield(row, :tree), i)[getfield(row, :idx)]
Tables.getcolumn(row::LazyEvent, i::Symbol) = getproperty(row, i)

@inline function Base.getproperty(evt::LazyEvent, s::Symbol)
    @inbounds getproperty(Core.getfield(evt, :tree), s)[Core.getfield(evt, :idx)]
end
Base.Tuple(evt::LazyEvent) = Tuple(getproperty(evt, s) for s in propertynames(evt))
Base.NamedTuple(evt::LazyEvent) = NamedTuple{propertynames(evt)}(Tuple(evt))
Base.collect(evt::LazyEvent) = NamedTuple(evt)

function Base.show(io::IO, evt::LazyEvent)
    idx = Core.getfield(evt, :idx)
    fields = propertynames(Core.getfield(evt, :tree))
    nfields = length(fields)
    sfields = nfields < 20 ? ": $(fields)" : ""
    println(io, "UnROOT.LazyEvent at index $(idx) with $(nfields) columns:")
    show(io, collect(evt))
end

function Base.show(io::IO, ::Type{<:LazyEvent})
    print(io, "UnROOT.LazyEvent")
end

struct LazyTree{T<:NamedTuple} <: AbstractVector{LazyEvent{T}}
    treetable::T
end

Base.eachcol(t::LazyTree) = values(getfield(t, :treetable))
Tables.schema(t::LazyTree) = Tables.Schema(names(t), [eltype(col) for col in eachcol(t)])
Tables.partitions(t::LazyTree) = (t[r] for r in _clusterranges(t))

Tables.rowaccess(::LazyTree) = true
Tables.rows(t::LazyTree) = t

Tables.columnaccess(::LazyTree) = true
# The internal NamedTuple already satisfies the Tables interface
Tables.columns(t::LazyTree) = getfield(t, :treetable)

function LazyTree(path::String, x...; kwargs...)
    LazyTree(ROOTFile(path), x...; kwargs...)
end

Base.propertynames(lt::LazyTree) = propertynames(Tables.columns(lt))
Base.getproperty(lt::LazyTree, s::Symbol) = getproperty(Tables.columns(lt), s)

Base.broadcastable(lt::LazyTree) = lt
Base.IndexStyle(::Type{<:LazyTree}) = IndexLinear()
Base.getindex(lt::LazyTree, row::Int) = LazyEvent(Tables.columns(lt), row)
# kept lazy for broadcasting purpose
Base.getindex(lt::LazyTree, row::CartesianIndex{1}) = LazyEvent(Tables.columns(lt), row[1])
function Base.getindex(lt::LazyTree, rang)
    bnames = propertynames(lt)
    branches = map(b->getproperty(lt, b)[rang], bnames)
    return LazyTree(NamedTuple{bnames}(branches))
end

"""
    LazyTreeView{T<:NamedTuple, I} <: AbstractVector{LazyEvent{T}}

A lazy, non-copying view into a subset of rows of a [`LazyTree`](@ref), returned by
`view(tree, idx)` / `@view tree[idx]`. It stores the parent tree's columns together
with the selected row `indices`, so indexing yields the exact same `LazyEvent{T}` as
the parent tree. In particular `eltype(@view tree[r]) === eltype(tree)`, which means a
method written for a concrete `LazyEvent{T}` accepts events from both a tree and a view
of it.
"""
struct LazyTreeView{T<:NamedTuple, I} <: AbstractVector{LazyEvent{T}}
    treetable::T
    indices::I
end

Base.IndexStyle(::Type{<:LazyTreeView}) = IndexLinear()
Base.size(v::LazyTreeView) = (length(getfield(v, :indices)),)
Base.getindex(v::LazyTreeView, i::Int) = LazyEvent(getfield(v, :treetable), getfield(v, :indices)[i])
Base.getindex(v::LazyTreeView, i::CartesianIndex{1}) = v[i[1]]
# keep sub-slicing lazy and eltype-stable
Base.getindex(v::LazyTreeView, r::AbstractVector{<:Integer}) =
    LazyTreeView(getfield(v, :treetable), getfield(v, :indices)[r])

Base.propertynames(v::LazyTreeView) = propertynames(getfield(v, :treetable))
Base.getproperty(v::LazyTreeView, s::Symbol) =
    view(getproperty(getfield(v, :treetable), s), getfield(v, :indices))
Base.names(v::LazyTreeView) = [String(x) for x in propertynames(v)]

Tables.columns(v::LazyTreeView) =
    map(col -> view(col, getfield(v, :indices)), getfield(v, :treetable))
Tables.columnaccess(::LazyTreeView) = true
Tables.rowaccess(::LazyTreeView) = true
Tables.rows(v::LazyTreeView) = v
Tables.schema(v::LazyTreeView) =
    Tables.Schema(names(v), [eltype(col) for col in values(Tables.columns(v))])

function Base.view(lt::LazyTree, idx...)
    return LazyTreeView(Tables.columns(lt), idx...)
end
# A LazyTreeView needs parent row numbers for both row and column access.
Base.view(lt::LazyTree, ::Colon) = view(lt, eachindex(lt))
Base.view(lt::LazyTree, mask::AbstractVector{Bool}) = view(lt, eachindex(lt)[mask])
Base.view(v::LazyTreeView, idx...) =
    LazyTreeView(getfield(v, :treetable), getfield(v, :indices)[idx...])

# a specific event
Base.getindex(lt::LazyTree, ::typeof(!), s) = lt[:, s]
Base.getindex(lt::LazyTree, ::Colon, s::Symbol) = getproperty(lt, s)
Base.getindex(lt::LazyTree, ::Colon, s::Int) = getproperty(lt, propertynames(lt)[s])
Base.getindex(lt::LazyTree, ::Colon, ss) = LazyTree(NamedTuple(propertynames(lt)[s]=>lt[:, s] for s in ss))
Base.getindex(lt::LazyTree, row::Int, col::Symbol) = lt[:, col][row]
Base.getindex(lt::LazyTree, rows::UnitRange, col::Symbol) = lt[:, col][rows]
Base.getindex(lt::LazyTree, row::Int, ::Colon) = lt[row]
Base.getindex(lt::LazyTree, row::AbstractVector, ::Colon) = lt[row]
Base.getindex(lt::LazyTree, ::Colon) = lt[1:end]

# allow enumerate() to be chunkable (eg with Threads.@threads)
Base.step(e::Iterators.Enumerate{LazyTree{T}}) where T = 1
Base.firstindex(e::Iterators.Enumerate{LazyTree{T}}) where T = firstindex(e.itr)
Base.lastindex(e::Iterators.Enumerate{LazyTree{T}}) where T = lastindex(e.itr)
Base.eachindex(e::Iterators.Enumerate{LazyTree{T}}) where T = eachindex(e.itr)
Base.getindex(e::Iterators.Enumerate{LazyTree{T}}, row::Int) where T = (row, LazyEvent(Tables.columns(e.itr), row))
# interfacing Table
Base.names(lt::LazyTree) = [String(x) for x in propertynames(lt)]
Base.length(lt::LazyTree) = length(first(Tables.columns(lt)))
Base.ndims(::Type{<:LazyTree}) = 1
Base.size(lt::LazyTree) = size(first(Tables.columns(lt))) # all column has the same size

"""
    chaintrees(ts)

Chain a collection of `LazyTree`s together to form a larger tree, every tree should
have identical branch names and types, we're not trying to re-implement SQL here.

## Example

```julia
julia> typeof(tree)
LazyTree with 1 branches:
a

julia> tree2 = UnROOT.chaintrees([tree,tree]);

julia> eltype(tree.a) == eltype(tree2.a)
true

julia> length(tree)
100

julia> length(tree2)
200

julia> eltype(tree)
UnROOT.LazyEvent{NamedTuple{(:a,), Tuple{LazyBranch{Int32, UnROOT.Nojagg, Vector{Int32}}}}}

julia> eltype(tree2)
UnROOT.LazyEvent{NamedTuple{(:a,), Tuple{SentinelArrays.ChainedVector{Int32, LazyBranch{Int32, UnROOT.Nojagg, Vector{Int32}}}}}}
```
"""
function chaintrees(ts)
    branch_names = propertynames(first(ts))
    res_branches = map(branch_names) do bname
        ChainedVector(getproperty.(ts, bname))
    end
    LazyTree(NamedTuple{branch_names}(res_branches))
end

Base.vcat(ts::LazyTree...) = chaintrees(collect(ts))
Base.reduce(::typeof(vcat), ts::AbstractVector{<:LazyTree}) = chaintrees(ts)

function getbranchnamesrecursive(obj)
    out = Vector{String}()
    for b in obj.fBranches.elements
        push!(out, b.fName)
        subs = getbranchnamesrecursive(b)
        !isempty(subs) && pop!(out)
        for subname in subs
            push!(out, "$(b.fName)/$(subname)")
        end
    end
    return out
end

"""
    LazyTree(f::ROOTFile, s::AbstractString, branch::Union{AbstractString, Regex})
    LazyTree(f::ROOTFile, s::AbstractString, branch::Vector{Union{AbstractString, Regex}})

Constructor for `LazyTree`, which is close to an `DataFrame` (interface wise),
and a lazy Table (speed wise). Looping over a `LazyTree` is fast and type
stable. Internally, `LazyTree` contains a typed table whose branch are [`LazyBranch`](@ref).
This means that at any given time only `N` baskets are cached, where `N` is the number of branches.

!!! note
    Accessing with `[start:stop]` will return a `LazyTree` with concrete internal table.

!!! warning
    Split branches are re-named, and the exact renaming may change. See 
    [Issue 156](https://github.com/JuliaHEP/UnROOT.jl/pull/156) for context.

# Example
```julia
julia> mytree = LazyTree(f, "Events", ["Electron_dxy", "nMuon", r"Muon_(pt|eta)\$"])
 Row │ Electron_dxy     nMuon   Muon_eta         Muon_pt
     │ Vector{Float32}  UInt32  Vector{Float32}  Vector{Float32}
─────┼───────────────────────────────────────────────────────────
 1   │ [0.000371]       0       []               []
 2   │ [-0.00982]       2       [0.53, 0.229]    [19.9, 15.3]
 3   │ []               0       []               []
 4   │ [-0.00157]       0       []               []
 ⋮   │     ⋮            ⋮             ⋮                ⋮
```
"""
function LazyTree(f::ROOTFile, s::AbstractString, branches; kwargs...)
    tree = f[s]
    if tree isa TTree
        return LazyTree(f, tree, s, branches; kwargs...)
    elseif tree isa RNTuple
        return LazyTree(tree, branches; kwargs...)
    end
    error("$s is not the name of a TTree or a RNTuple.")
end

function normalize_branchname(s::AbstractString)
    # split by `.` or `/`
    norm_name = s
    v = split(s, r"\.|\/")
    if length(v) >= 2 # only normalize name when branches are split
        head = v[1]
        tail = v[2:end]
        # remove duplicate info (only consecutive occurrences)
        idx = 1
        for e ∈ tail
            e != head && break
            idx += 1
        end
        elements = tail[idx:end]
        # remove known split branch information
        filter!(e -> e != "fCoordinates", elements)
        norm_name = join([head; elements], "_")
    end
    norm_name
end

"""
    function LazyTree(f::ROOTFile, tree::TTree, treepath, branches; sink = LazyTree)

Creates a lazy tree object of the selected branches only. `branches` is vector
of `String`, `Regex` or `Pair{Regex, SubstitutionString}`, where the first item
is the regex selector and the second item the rename pattern. An alternative 
container can be used by providing a sink function. The sink function must take as
argument an table with a Tables.jl interface. The table columns are filled with 
LazyBranch objects.

"""
function LazyTree(f::ROOTFile, tree::TTree, treepath, branches; sink = LazyTree)
    d = Dict{Symbol,LazyBranch}()
    _m(r::Regex) = Base.Fix1(occursin, r)
    all_bnames = getbranchnamesrecursive(tree)
    # rename_map = Dict{Regex, SubstitutionString{String}}()
    all_bnames_set = Set(all_bnames)
    res_bnames = Pair{String, String}[]
    for b in branches
        if b isa Regex
            append!(res_bnames, [_b => normalize_branchname(_b) for _b ∈ filter(_m(b), all_bnames)])
        elseif b isa Pair{Regex, SubstitutionString{String}}
            append!(res_bnames, [_b => replace(_b, first(b) => last(b)) for _b ∈ filter(_m(first.(b)), all_bnames)])
        elseif b isa AbstractString
            double_prefix = "$b/$b"
            container_prefix = "$b/"
            if any(n -> startswith(n, double_prefix), all_bnames)
                # Double-prefix split class (e.g. "Electron/Electron.pt")
                append!(res_bnames, [_b => normalize_branchname(_b) for _b ∈ filter(n -> startswith(n, double_prefix), all_bnames)])
            elseif b ∉ all_bnames_set && any(n -> startswith(n, container_prefix), all_bnames)
                # Container branch (split class without repeated prefix, e.g. "ODEvent/member")
                # Strip the container prefix so column names are just "memberName"
                append!(res_bnames, [_b => normalize_branchname(chop(_b, head=length(b)+1, tail=0)) for _b ∈ filter(n -> startswith(n, container_prefix), all_bnames)])
            else
                push!(res_bnames, String(b) => normalize_branchname(b))
            end
        else
            error("branch selection must be string or regex")
        end
    end
    unique!(res_bnames)
    for (b, norm_name) in res_bnames
        d[Symbol(norm_name)] = LazyBranch(f, "$treepath/$b")
    end

    if sink == LazyTree
	return LazyTree(NamedTuple{Tuple(keys(d))}(values(d)))
    else
    	return sink(Tables.CopiedColumns(d))
    end
end

function LazyTree(f::ROOTFile, s::AbstractString; kwargs...)
    return LazyTree(f, s, keys(f[s]); kwargs...)
end

function LazyTree(f::ROOTFile, s::AbstractString, branch::Union{AbstractString,Regex}; kwargs...)
    return LazyTree(f, s, [branch]; kwargs...)
end

function Base.iterate(tree::T, idx=1) where {T<:LazyTree}
    idx > length(tree) && return nothing
    return LazyEvent(Tables.columns(tree), idx), idx + 1
end

function Base.getindex(ba::LazyBranch{T,J,B}, range::UnitRange) where {T,J,B}
    isempty(range) && return T[]
    checkbounds(ba, range)
    ib1 = _basket_index(ba, first(range))
    ib2 = _basket_index(ba, last(range))
    iths = [_basket_address(ba, ib) for ib in ib1:ib2]
    offset = ba.fEntry[ib1]
    range = (first(range)-offset):(last(range)-offset)
    data = basketarray(ba, iths)
    # no need to copy when the requested range spans exactly the baskets read
    range == eachindex(data) && return data
    return data[range]
end

_clusterranges(t::LazyTree) = _clusterranges([getproperty(t,p) for p in propertynames(t)])
function _clusterranges(lbs::AbstractVector{<:LazyBranch})
    basketentries = [lb.fEntry for lb in lbs]
    common = mapreduce(Set, ∩, basketentries) |> collect |> sort
    return [common[i]+1:common[i+1] for i in 1:length(common)-1]
end
_clusterbytes(t::LazyTree; kw...) = _clusterbytes([getproperty(t,p) for p in propertynames(t)]; kw...)
function _clusterbytes(lbs::AbstractVector{<:LazyBranch}; compressed=false)
    basketentries = [lb.fEntry for lb in lbs]
    common = mapreduce(Set, ∩, basketentries) |> collect |> sort
    bytes = zeros(Float64, length(common)-1)
    for lb in lbs
        b = lb.b
        finflate = compressed ? 1.0 : (b.fZipBytes == 0 ? 1.0 : b.fTotBytes/b.fZipBytes)
        entries = lb.fEntry
        nb = numbaskets(b)
        # on-disk baskets have a recorded size; the embedded basket (if any) is
        # counted with its uncompressed data size
        basketbytes = Float64[b.fBasketBytes[1:nb] * finflate; [Float64(length(bk.data)) for bk in b.fBaskets.elements if bk isa RecoveredTBasket]]
        basketbytes = basketbytes[1:min(end, length(entries) - 1)]
        iclusters = searchsortedlast.(Ref(common), entries[1:end-1])
        pairs = zip(iclusters, basketbytes)
        sumbytes = [sum(last.(g)) for g in groupby(first, pairs)]
        bytes .+= sumbytes
    end
    return bytes
end
