# This file is a part of Julia. License is MIT: https://julialang.org/license

using ..Threads: Condition, AbstractSchedule, StaticSchedule, FairSchedule, threading_run,
    _chunk_bounds, _greedy_channel, _comprehension_result
using ..Base: @sync, wait, fetch, waitall, waitany, current_task, Event, Channel, Semaphore,
    ReentrantLock, @lock, OncePerTask, _return_type, _iterator_upper_bound, Generator,
    _InitialValue

function _check_ntasks(ntasks::Integer)
    ntasks >= 1 || throw(ArgumentError(LazyString("ntasks must be at least 1, got ", ntasks)))
    return Int(ntasks)
end

_collect_input(itr) = itr isa AbstractArray ? itr : collect(itr)

function _foreach_index(g, inds, threadpool::Symbol, ntasks::Integer)
    _check_spawn_pool(threadpool)
    n = min(_check_ntasks(ntasks), length(inds))
    n == 0 && return nothing
    threading_run(false, n, threadpool) do tid
        loop_first, loop_last = _chunk_bounds(inds, n, tid)
        for k in loop_first:loop_last
            g(@inbounds inds[k])
        end
    end
    return nothing
end

"""
    Tasks.foreach(f, itr; threadpool::Symbol=:default, ntasks::Integer=Tasks.poolsize(threadpool))

Call `f(x)` for each element `x` of `itr`, spread over at most `ntasks` tasks spawned into
`threadpool`, and wait for all of them to finish.

Each task gets one contiguous chunk of the elements, of nearly equal length. When some
elements take much longer than others, the slowest chunk sets the run time; pass a larger
`ntasks` to balance the work at a higher cost per task. An iterable that is not an array
is first collected into one, unless its length is unknown: then each task takes the next
element from a shared [`Channel`](@ref) instead. The method for a `Channel` takes extra
options, described in its own docstring.

The calls to `f` can run at the same time and in any order, so `f` must not write to
state that other calls read or write, unless it uses a lock or atomic operations. If a call
throws, it is unspecified which of the remaining calls run. Once all tasks have finished,
the errors are rethrown in a [`CompositeException`](@ref).

`Tasks.foreach` is the same function as `Threads.foreach`. It is the function form of a
[`Threads.@threads`](@ref) loop.

!!! compat "Julia 1.15"
    Methods other than `Threads.foreach(f, ::Channel)` require Julia 1.15 or later.

# Examples
```jldoctest
julia> counts = zeros(Int, 4);

julia> Tasks.foreach(eachindex(counts)) do i
           counts[i] = i^2
       end

julia> counts
4-element Vector{Int64}:
  1
  4
  9
 16
```
"""
function foreach(f, A::AbstractArray; threadpool::Symbol=:default,
                 ntasks::Integer=poolsize(threadpool))
    _foreach_index(i -> f(@inbounds A[i]), eachindex(A), threadpool, ntasks)
end

function foreach(f::F, itr; threadpool::Symbol=:default,
                 ntasks::Integer=poolsize(threadpool)) where F
    if !(Base.IteratorSize(itr) isa Base.SizeUnknown)
        return foreach(f, collect(itr); threadpool, ntasks)
    end
    _check_spawn_pool(threadpool)
    ntasks = _check_ntasks(ntasks)
    ch = _greedy_channel(itr, ntasks, threadpool)
    try
        foreach(f, ch; schedule=StaticSchedule(), threadpool, ntasks)
    catch
        # Unblock the producer if the workers stopped before taking every element.
        close(ch)
        rethrow()
    end
    return nothing
end

"""
    Tasks.foreach(f, channel::Channel;
                  schedule::Threads.AbstractSchedule=Threads.FairSchedule(),
                  threadpool::Symbol=:default, ntasks=Tasks.poolsize(threadpool))

Similar to `foreach(f, channel)`, but iteration over `channel` and calls to
`f` are split across `ntasks` tasks spawned by `Threads.@spawn` into
`threadpool`. This function will wait for all internally spawned tasks to complete
before returning.

If `schedule isa FairSchedule`, `Threads.foreach` will attempt to spawn tasks in a
manner that enables Julia's scheduler to more freely load-balance work items across
threads. This approach generally has higher per-item overhead, but may perform
better than `StaticSchedule` in concurrency with other multithreaded workloads.

If `schedule isa StaticSchedule`, `Threads.foreach` will spawn tasks in a manner
that incurs lower per-item overhead than `FairSchedule`, but is less amenable
to load-balancing. This approach thus may be more suitable for fine-grained,
uniform workloads, but may perform worse than `FairSchedule` in concurrency
with other multithreaded workloads.

# Examples
```julia-repl
julia> n = 20

julia> c = Channel{Int}(ch -> foreach(i -> put!(ch, i), 1:n), 1)

julia> d = Channel{Int}(n) do ch
           f = i -> put!(ch, i^2)
           Threads.foreach(f, c)
       end

julia> collect(d)
collect(d) = [1, 4, 9, 16, 25, 36, 49, 64, 81, 100, 121, 144, 169, 196, 225, 256, 289, 324, 361, 400]
```

!!! compat "Julia 1.6"
    This function requires Julia 1.6 or later.

!!! compat "Julia 1.15"
    The `threadpool` keyword argument requires Julia 1.15 or later.
"""
function foreach(f, channel::Channel;
                 schedule::AbstractSchedule=FairSchedule(),
                 threadpool::Symbol=:default,
                 ntasks=poolsize(threadpool))
    _check_spawn_pool(threadpool)
    apply = _apply_for_schedule(schedule)
    stop = Threads.Atomic{Bool}(false)
    @sync for _ in 1:ntasks
        @spawn threadpool try
            for item in channel
                $apply(f, item)
                # do `stop[] && break` after `f(item)` to avoid losing `item`.
                # this isn't super comprehensive since a task could still get
                # stuck on `take!` at `for item in channel`. We should think
                # about a more robust mechanism to avoid dropping items. See also
                # https://github.com/JuliaLang/julia/pull/34543#discussion_r422695217
                stop[] && break
            end
        catch
            @atomic stop[] = true
            rethrow()
        end
    end
    return nothing
end

_apply_for_schedule(::StaticSchedule) = (f, x) -> f(x)
_apply_for_schedule(::FairSchedule) = (f, x) -> wait(@spawn :samepool f(x))

"""
    Tasks.map(f, itr; threadpool::Symbol=:default, ntasks::Integer=Tasks.poolsize(threadpool))

Return the array `[f(x) for x in itr]`, computing the calls to `f` in parallel over at most
`ntasks` tasks spawned into `threadpool`. Each task gets one contiguous chunk of the
elements, of nearly equal length.

The result has the shape and element type that the comprehension would have. So, unlike
`map`, the result is always a new `Array`, whatever type `itr` is. The calls to `f` can run
at the same time and in any order. If a call throws, it is unspecified which of the
remaining calls run. Once all tasks have finished, the errors are rethrown in a
[`CompositeException`](@ref).

This is the function form of a [`Threads.@threads`](@ref) comprehension. To combine the
results, use [`Tasks.mapreduce`](@ref).

!!! compat "Julia 1.15"
    This function requires Julia 1.15 or later.

# Examples
```jldoctest
julia> Tasks.map(x -> x^2, [1 2; 3 4])
2×2 Matrix{Int64}:
 1   4
 9  16
```
"""
function map(f, itr; threadpool::Symbol=:default, ntasks::Integer=poolsize(threadpool))
    _check_ntasks(ntasks)
    ET = _return_type(_iterator_upper_bound, Tuple{typeof(Generator(f, itr))})
    A = _collect_input(itr)
    result = similar(Array{ET}, axes(A))
    _foreach_index(eachindex(result, A), threadpool, ntasks) do i
        x = @inbounds A[i]
        y = f(x)
        @inbounds result[i] = y
    end
    return _comprehension_result(result, ET)
end

function _chunk_mapreduce(f, op, A, inds, loop_first::Int, loop_last::Int, kw)
    return Base.mapreduce(op, loop_first:loop_last; kw...) do k
        f(@inbounds A[inds[k]])
    end
end

"""
    Tasks.mapreduce(f, op, itr; [init], threadpool::Symbol=:default,
                    ntasks::Integer=Tasks.poolsize(threadpool))

Like `mapreduce(f, op, itr)`, but compute in parallel over at most `ntasks` tasks spawned
into `threadpool`. Each task reduces one contiguous chunk of the elements, of nearly equal
length, and the results of the chunks are then reduced in order.

`op` must be associative, and `init`, if given, must be a neutral element for `op`, since
it may be used once per chunk. The calls to `f` can run at the same time and in any order.
If a call throws, it is unspecified which of the remaining calls run. Once all tasks have
finished, the errors are rethrown in a [`CompositeException`](@ref).

Each task keeps its own running result, so this is the safe replacement for accumulating
into an array indexed by [`Threads.threadid`](@ref).

!!! compat "Julia 1.15"
    This function requires Julia 1.15 or later.

# Examples
```jldoctest
julia> Tasks.mapreduce(x -> x^2, +, 1:100)
338350

julia> Tasks.mapreduce(identity, max, Int[]; init=0)
0
```
"""
function mapreduce(f, op, itr; init=_InitialValue(), threadpool::Symbol=:default,
                   ntasks::Integer=poolsize(threadpool))
    kw = init isa _InitialValue ? (;) : (; init)
    return _mapreduce(f, op, itr, kw, threadpool, ntasks)
end

function _mapreduce(f::F, op::OP, itr, kw::NamedTuple, threadpool::Symbol,
                    ntasks::Integer) where {F, OP}
    _check_spawn_pool(threadpool)
    A = _collect_input(itr)
    n = min(_check_ntasks(ntasks), length(A))
    n == 0 && return Base.mapreduce(f, op, A; kw...)
    inds = eachindex(A)
    PT = _return_type(_chunk_mapreduce,
                      Tuple{typeof(f), typeof(op), typeof(A), typeof(inds), Int, Int, typeof(kw)})
    partials = Vector{PT}(undef, n)
    threading_run(false, n, threadpool) do tid
        loop_first, loop_last = _chunk_bounds(inds, n, tid)
        partials[tid] = _chunk_mapreduce(f, op, A, inds, loop_first, loop_last, kw)
    end
    return Base.reduce(op, partials; kw...)
end
