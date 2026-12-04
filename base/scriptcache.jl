# This file is a part of Julia. License is MIT: https://julialang.org/license

# A cache of the code a script compiles, disabled by `JULIA_SCRIPT_CACHE=0`.
# Before the first run of a script exits, it records the specializations it compiled and
# builds a package image of them. Later runs load that image as soon as the packages the
# script loaded are loaded, so the script's calls into them need no compilation.
module ScriptCache

using ..Base: PkgId, loaded_modules, package_callbacks, specializations, visit,
    OLDEST_EDITION, PkgLoadSpec, compilecache, _tryrequire_from_serialized, uniontypes

const MAX_CACHES = 32

enabled() = !(lowercase(get(ENV, "JULIA_SCRIPT_CACHE", "")) in ("0", "false", "no", "off")) &&
    !isempty(Base.DEPOT_PATH) && !Base.generating_output() &&
    Base.JLOptions().use_compiled_modules == 1 && Base.JLOptions().use_pkgimages != 0

struct Entry
    name::String
    script::String
    triggers::Vector{PkgId}
    cachefile::String
end

const pending = Ref{Union{Nothing,Entry}}(nothing)
const loaded = Ref(false)

# Any change to the script, the environment, Julia or the code generation options starts a new cache.
function cache_name(script::String)
    h = hash(abspath(script))
    h = hash(read(script, String), h)
    h = hash(something(Base.active_project(), ""), h)
    h = hash(Base.module_build_id(Base), h)
    h = hash(unsafe_string(Base.JLOptions().image_file), h)
    h = hash(Base.CacheFlags(), h)
    return "ScriptCache_" * string(h; base = 16)
end

# The image goes where the image of a package without a UUID goes, in the first depot.
cachefile(name::String) = joinpath(Base.DEPOT_PATH[1], Base.cache_file_entry(PkgId(name))...) * ".ji"
# the log of a build that is running, or that failed
logfile(cachefile::String) = chopsuffix(cachefile, ".ji") * ".log"

# Called before the script runs. Any problem with the cache means the script runs without it.
function start(script::String)
    try
        name = cache_name(script)
        file = cachefile(name)
        if isfile(file) && isfile(Base.ocachefile_from_cachefile(file))
            pending[] = Entry(name, script, image_packages(name, file), file)
            push!(package_callbacks, on_package_loaded)
            try_load()
        elseif !isfile(logfile(file))
            # a build that failed is not tried again until something in the cache key changes
            atexit(code -> code == 0 && record(name, false))
        end
    catch err
        @debug "script cache: not used" exception = err
    end
    nothing
end

# The packages the image imports, from its header.
function image_packages(name::String, file::String)
    requires = Base.parse_cache_header(file)[2][3]
    return PkgId[dep for (mod, dep) in requires if mod.name == name]
end

on_package_loaded(::PkgId) = try_load()

function try_load()
    entry = pending[]
    (entry === nothing || loaded[]) && return
    all(p -> haskey(loaded_modules, p), entry.triggers) || return
    loaded[] = true
    try
        # in the same world as `require`, so that loaded packages can't invalidate the loading code
        world = Base._require_world_age[]
        world == typemax(UInt) && (world = Base.get_world_counter())
        # without running package callbacks, which would treat the image as a package
        @lock Base.require_lock begin
            m = Base.invoke_in_world(world, _tryrequire_from_serialized, PkgId(entry.name), entry.cachefile,
                                     Base.ocachefile_from_cachefile(entry.cachefile))
            m isa Module || throw(m)
        end
        # marks the cache as recently used, for pruning
        touch(entry.cachefile)
    catch err
        # the image no longer matches the loaded packages, so record this run instead
        @debug "script cache: image not loaded" exception = err
        try
            atexit(code -> code == 0 && record(entry.name, true))
        catch
        end
    end
    nothing
end

# The packages in the active project that the script loaded. Their dependencies load with them.
function script_packages()
    pkgs = PkgId[]
    project = Base.active_project()
    (project === nothing || !isfile(project)) && return pkgs
    deps = get(Base.parsed_toml(project), "deps", nothing)
    deps isa AbstractDict || return pkgs
    for (name, uuid) in deps
        pkg = PkgId(Base.UUID(uuid::String), name)
        haskey(loaded_modules, pkg) && !Base.in_sysimage(pkg) && push!(pkgs, pkg)
    end
    return pkgs
end

# Does the type mention anything defined in Main? Such code cannot be saved in an image.
function involves_main(@nospecialize(T), depth::Int = 0)
    depth > 32 && return true
    if T isa DataType
        Base.moduleroot(T.name.module) === Main && return true
        for p in T.parameters
            involves_main(p, depth + 1) && return true
        end
        return false
    elseif T isa Union
        return involves_main(T.a, depth + 1) || involves_main(T.b, depth + 1)
    elseif T isa UnionAll
        return involves_main(T.var, depth + 1) || involves_main(T.body, depth + 1)
    elseif T isa TypeVar
        return involves_main(T.lb, depth + 1) || involves_main(T.ub, depth + 1)
    elseif T isa Core.TypeofVararg
        return isdefined(T, :T) && involves_main(T.T, depth + 1)
    elseif T isa Symbol || T isa Module
        return T === Main
    else
        return involves_main(typeof(T), depth + 1)
    end
end

function qualified(m::Module, name::Symbol)
    ex = nothing
    for s in fullname(m)
        ex = ex === nothing ? s : Expr(:., ex, QuoteNode(s))
    end
    return Expr(:., ex, QuoteNode(name))
end

bound(m::Module, name::Symbol, @nospecialize(x)) = isdefined(m, name) && getglobal(m, name) === x

function exprs_of(@nospecialize(xs), ex::Expr)
    for x in xs
        e = type_expr(x)
        e === nothing && return nothing
        push!(ex.args, e)
    end
    return ex
end

# An expression that evaluates to `x` where every loaded package is bound by name, or
# `nothing`. This is much faster than printing types with `show`, which matters at exit.
function type_expr(@nospecialize(x))
    if x isa Core.TypeEq
        return exprs_of((x.T,), Expr(:curly, qualified(Core, :Type)))
    elseif x isa Core.TypeEgal
        return exprs_of((x.T,), Expr(:curly, qualified(Core, :TypeEgal)))
    elseif x === Union{}
        return Expr(:curly, qualified(Core, :Union))
    elseif x isa DataType
        if isdefined(x, :instance) && x.instance isa Function
            f = x.instance
            m, s = parentmodule(f), nameof(f)
            bound(m, s, f) && return Expr(:call, :typeof, qualified(m, s))
        end
        tn = x.name
        bound(tn.module, tn.name, tn.wrapper) || return nothing
        head = qualified(tn.module, tn.name)
        x === tn.wrapper && return head
        return exprs_of(x.parameters, Expr(:curly, head))
    elseif x isa Union
        return exprs_of(uniontypes(x), Expr(:curly, qualified(Core, :Union)))
    elseif x isa UnionAll
        body = type_expr(x.body)
        v = x.var
        ub = v.ub === Any ? :Any : type_expr(v.ub)
        lb = v.lb === Union{} ? nothing : type_expr(v.lb)
        (body === nothing || ub === nothing || v.lb !== Union{} && lb === nothing) && return nothing
        tv = lb === nothing ? Expr(:<:, v.name, ub) : Expr(:comparison, lb, :<:, v.name, :<:, ub)
        return Expr(:where, body, tv)
    elseif x isa TypeVar
        return x.name
    elseif x isa Core.TypeofVararg
        args = isdefined(x, :N) ? (x.T, x.N) : isdefined(x, :T) ? (x.T,) : ()
        return exprs_of(args, Expr(:curly, qualified(Core, :Vararg)))
    elseif x isa Union{Int,Bool,Char,Float64}
        return x # other number types are written by their bits, so a literal can't change type
    elseif x === nothing
        return :nothing
    elseif x isa Symbol
        return QuoteNode(x)
    elseif x isa Module
        p = parentmodule(x)
        return p === x ? nameof(x) : qualified(p, nameof(x))
    elseif x isa Tuple
        return exprs_of(x, Expr(:tuple))
    elseif isbits(x)
        te = type_expr(typeof(x))
        te === nothing && return nothing
        if isprimitivetype(typeof(x))
            n = sizeof(x)
            U = n == 1 ? UInt8 : n == 2 ? UInt16 : n == 4 ? UInt32 : n == 8 ? UInt64 : n == 16 ? UInt128 : nothing
            U === nothing && return nothing
            return Expr(:call, qualified(Core.Intrinsics, :bitcast), te, Core.Intrinsics.bitcast(U, x))
        end
        # assumes the default constructor; a mismatch only costs that one signature
        return exprs_of(ntuple(i -> getfield(x, i), nfields(x)), Expr(:call, te))
    end
    return nothing
end

function compiled_signatures()
    sigs = Any[]
    visit(Core.methodtable) do method
        method isa Method || return
        Base.moduleroot(method.module) === Main && return
        for mi in specializations(method)
            mi isa Core.MethodInstance || continue
            isdefined(mi, :cache) || continue
            ci = mi.cache
            while true
                if ci.owner === nothing && ci.invoke != C_NULL &&
                        ccall(:jl_object_in_image, UInt8, (Any,), ci) == 0
                    T = mi.specTypes
                    # `precompile` crashes on a `UnionAll` signature (#62692)
                    if T isa DataType && !Base.has_free_typevars(T) && !involves_main(T)
                        push!(sigs, T)
                    end
                    break
                end
                isdefined(ci, :next) || break
                ci = ci.next
            end
        end
    end
    return sigs
end

# Called at exit of a successful run that found no usable image. `replace` is set when the
# image failed to load, and otherwise an image that another run built meanwhile is kept.
function record(name::String, replace::Bool)
    enabled() || return # the script may have turned it off
    try
        lines = String[]
        for T in compiled_signatures()
            ex = type_expr(T)
            ex === nothing || push!(lines, string(ex))
        end
        isempty(lines) && return
        file = cachefile(name)
        dir = dirname(file)
        mkpath(dir)
        prune(dir, MAX_CACHES - 1)
        # only one of the runs that exit at the same time builds, and none in a read-only depot
        log = logfile(file)
        close(Base.Filesystem.open(log, Base.JL_O_WRONLY | Base.JL_O_CREAT | Base.JL_O_EXCL, 0o644))
        if !replace && isfile(file)
            rm(log; force = true)
            return
        end
        @info "Saving the code this script compiled, so that later runs start faster. Set `JULIA_SCRIPT_CACHE=0` to turn this off."
        # the source stays next to the image, as the source of a package image does
        write(joinpath(dir, name * ".txt"), join(lines, '\n'))
        src = joinpath(dir, name * ".jl")
        write(src, source(name, script_packages()))
        build = addenv(`$(Base.julia_cmd()) --startup-file=no --project=$(something(Base.active_project(), "@."))
                        -e "Base.ScriptCache.build($(repr(name)), $(repr(src)))"`, "JULIA_SCRIPT_CACHE" => "0")
        open(io -> success(pipeline(build; stdout = io, stderr = io)), log, "w") && rm(log)
    catch err
        @debug "script cache: recording failed" exception = err
    end
    nothing
end

# Removes the least recently used caches beyond `keep`, with all their files.
function prune(root::String, keep::Int)
    isdir(root) || return
    files = readdir(root)
    stems = unique!([split(f, '.')[1] for f in files if startswith(f, "ScriptCache_")])
    length(stems) > keep || return
    used(stem) = maximum(mtime(joinpath(root, f)) for f in files if startswith(f, stem * "."))
    sort!(stems; by = used)
    for stem in stems[1:end-keep], f in files
        startswith(f, stem * ".") && rm(joinpath(root, f); force = true, recursive = true)
    end
end

function source(name::String, triggers::Vector{PkgId})
    io = IOBuffer()
    println(io, "module ", name)
    for p in triggers
        println(io, "import ", p.name)
    end
    print(io, """
        for (_, mod) in Base.loaded_modules
            s = nameof(mod)
            isdefined(@__MODULE__, s) || Core.eval(@__MODULE__, Expr(:const, Expr(:(=), s, mod)))
        end
        for line in eachline(joinpath(@__DIR__, $(repr(name * ".txt"))))
            try
                precompile(Core.eval(@__MODULE__, Meta.parse(line)))
            catch
            end
        end
        end
        """)
    return String(take!(io))
end

# Runs in the process that builds the image.
function build(name::String, src::String)
    result = compilecache(PkgId(name), PkgLoadSpec(src, OLDEST_EDITION))
    result isa Tuple || error("script cache: building $name failed")
    nothing
end

end # module ScriptCache
