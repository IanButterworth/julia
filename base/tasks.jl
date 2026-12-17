# This file is a part of Julia. License is MIT: https://julialang.org/license

"""
    Tasks

Concurrency and parallelism with tasks: starting them, waiting for them, running loops over
data in parallel, and sharing state between them.

Julia runs tasks on a pool of threads, and a task can move to another thread whenever it
yields. So code written with `Tasks` deals only with tasks and never with thread identity.
The thread layer (thread ids, threadpool layout, `@threadcall`, `Threads.Atomic`) stays in
[`Threads`](@ref lib-multithreading), for code that really works at that level.

Most names here are the same objects as in `Base` or `Threads`, for example
`Tasks.@spawn === Threads.@spawn`, and `Tasks.Condition === Threads.Condition` (the
thread-safe condition). The new functions are [`Tasks.spawn`](@ref),
[`Tasks.foreach`](@ref), [`Tasks.map`](@ref), [`Tasks.mapreduce`](@ref) and
[`Tasks.poolsize`](@ref).

!!! compat "Julia 1.15"
    The `Tasks` module requires Julia 1.15 or later.
"""
module Tasks

using ..Threads: threadpoolsize, _spawn_pool, _spawn_set_thrpool

public spawn, @spawn, @sync, wait, fetch, waitall, waitany, current_task,
       foreach, map, mapreduce, poolsize,
       Condition, Event, Channel, Semaphore, ReentrantLock, @lock, OncePerTask

function _check_spawn_pool(pool::Symbol)
    if !(pool === :default || pool === :interactive || pool === :samepool)
        throw(ArgumentError(LazyString("unsupported threadpool `", pool,
            "`; expected :default, :interactive or :samepool")))
    end
    return pool
end

function _spawn_task(@nospecialize(f), tp::Symbol, reserved_stack::Int=0)
    task = Task(f, reserved_stack)
    task.sticky = false
    _spawn_set_thrpool(task, tp)
    return task
end

"""
    Tasks.@spawn [:default|:interactive|:samepool] expr

Create a [`Task`](@ref) and [`schedule`](@ref) it to run on any available
thread in the specified threadpool: `:default`, `:interactive`, or `:samepool`
to use the same as the caller. `:default` is used if unspecified. The task is
allocated to a thread once one becomes available. To wait for the task to
finish, call [`wait`](@ref) on the result of this macro, or call
[`fetch`](@ref) to wait and then obtain its return value.

Values can be interpolated into `@spawn` via `\$`, which copies the value
directly into the constructed underlying closure. This allows you to insert
the _value_ of a variable, isolating the asynchronous code from changes to
the variable's value in the current task.

`Threads.@spawn` is the same macro.

!!! note
    The thread that the task runs on may change if the task yields, therefore `threadid()` should not
    be treated as constant for a task. See [`Task Migration`](@ref man-task-migration), and the broader
    [multi-threading](@ref man-multithreading) manual for further important caveats.
    See also the chapter on [threadpools](@ref man-threadpools).

!!! compat "Julia 1.3"
    This macro is available as of Julia 1.3.

!!! compat "Julia 1.4"
    Interpolating values via `\$` is available as of Julia 1.4.

!!! compat "Julia 1.9"
    A threadpool may be specified as of Julia 1.9.

!!! compat "Julia 1.12"
    The same threadpool may be specified as of Julia 1.12.

# Examples
```julia-repl
julia> t() = println("Hello from ", Threads.threadid());

julia> tasks = fetch.([Threads.@spawn t() for i in 1:4]);
Hello from 1
Hello from 1
Hello from 3
Hello from 4
```
"""
macro spawn(args...)
    tp = QuoteNode(:default)
    na = length(args)
    if na == 2
        ttype, ex = args
        if ttype isa QuoteNode
            ttype = ttype.value
            if !in(ttype, (:interactive, :default, :samepool))
                throw(ArgumentError(LazyString("unsupported threadpool in @spawn: ", ttype)))
            end
            tp = QuoteNode(ttype)
        else
            tp = ttype
        end
    elseif na == 1
        ex = args[1]
    else
        throw(ArgumentError("wrong number of arguments in @spawn"))
    end

    letargs = Base._lift_one_interp!(ex)

    thunk = Base.replace_linenums!(:(()->($(esc(ex)))), __source__)
    var = esc(Base.sync_varname)
    quote
        let $(letargs...)
            local task = _spawn_task($thunk, $(esc(tp)))
            if $(Expr(:islocal, var))
                put!($var, task)
            end
            schedule(task)
            task
        end
    end
end

"""
    Tasks.spawn(f; threadpool::Symbol=:default, reserved_stack::Integer=0)::Task

Create a [`Task`](@ref) that runs `f()`, schedule it to run on any thread of `threadpool`,
and return it. This is the function form of [`Tasks.@spawn`](@ref).

`threadpool` is `:default`, `:interactive`, or `:samepool` for the threadpool of the
calling task. If that threadpool has no threads, the task runs in `:default`.
`reserved_stack` is the stack size in bytes, as for [`Task`](@ref); `0` uses the default
size.

Unlike `@spawn`, `spawn` does not add the task to an enclosing [`@sync`](@ref) block,
because `@sync` only sees the `@spawn` calls written inside it. Wait for the returned task
with [`wait`](@ref) or [`fetch`](@ref), or for several with [`waitall`](@ref).

The task may run on a different thread each time it resumes. Keep per-task state in the
task itself, for example with [`OncePerTask`](@ref), not in an array indexed by
[`Threads.threadid`](@ref).

!!! compat "Julia 1.15"
    This function requires Julia 1.15 or later.

# Examples
```jldoctest
julia> t = Tasks.spawn(() -> sum(1:10));

julia> fetch(t)
55

julia> ts = [Tasks.spawn(() -> i^2) for i in 1:4];

julia> fetch.(ts)
4-element Vector{Int64}:
  1
  4
  9
 16
```
"""
function spawn(@nospecialize(f); threadpool::Symbol=:default, reserved_stack::Integer=0)
    _check_spawn_pool(threadpool)
    reserved_stack >= 0 || throw(ArgumentError("reserved_stack must not be negative"))
    return schedule(_spawn_task(f, threadpool, Int(reserved_stack)))
end

"""
    Tasks.poolsize(threadpool::Symbol=:default)::Int

Return the number of threads that tasks spawned into `threadpool` can run on.
`threadpool` is `:default`, `:interactive` or `:samepool`, as for [`Tasks.spawn`](@ref).

Use this to decide how many tasks to split a parallel computation into. It is not a bound
on [`Threads.threadid`](@ref): the process can have threads in other pools too.

If `threadpool` has no threads, tasks spawned into it run in `:default`, so this returns
the size of `:default`.

!!! compat "Julia 1.15"
    This function requires Julia 1.15 or later.
"""
poolsize(threadpool::Symbol=:default) = threadpoolsize(_spawn_pool(_check_spawn_pool(threadpool)))

# Defined early so that the thread layer can re-export it. Its methods need channels, so
# they are added later.
function foreach end

end
