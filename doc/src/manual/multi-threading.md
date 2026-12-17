# [Multi-Threading](@id man-multithreading)

Visit this [blog post](https://julialang.org/blog/2019/07/multithreading/) for a presentation
of Julia multi-threading features.

## Starting Julia with multiple threads

By default, Julia starts up with 2 threads of execution; 1 worker thread and 1 interactive thread.
This can be verified by using the command [`Threads.nthreads()`](@ref):

```julia
julia> Threads.nthreads(:default)
1
julia> Threads.nthreads(:interactive)
1
```

The number of execution threads is controlled either by using the
`-t`/`--threads` command line argument or by using the
[`JULIA_NUM_THREADS`](@ref JULIA_NUM_THREADS) environment variable. When both are
specified, then `-t`/`--threads` takes precedence.

The number of threads can either be specified as an integer (`--threads=4`) or as `auto`
(`--threads=auto`), where `auto` tries to infer a useful default number of threads to use
(see [Command-line Options](@ref command-line-interface) for more details).

See [threadpools](@ref man-threadpools) for how to control how many `:default` and `:interactive` threads are in
each threadpool.

!!! compat "Julia 1.5"
    The `-t`/`--threads` command line argument requires at least Julia 1.5.
    In older versions you must use the environment variable instead.

!!! compat "Julia 1.7"
    Using `auto` as value of the environment variable [`JULIA_NUM_THREADS`](@ref JULIA_NUM_THREADS) requires at least Julia 1.7.
    In older versions, this value is ignored.

!!! compat "Julia 1.12"
    The default number of threads changed in Julia 1.12. Prior versions default to 1 (default thread pool) thread.
    If the number of threads is set to 1 by either doing `-t1` or `JULIA_NUM_THREADS=1` an interactive thread will not be spawned.

Let's start Julia with 4 threads:

```bash
$ julia --threads 4
```

Let's verify that tasks we spawn can run on 4 threads.

```jldoctest; filter = r"[0-9]+"
julia> Tasks.poolsize()
4
```

!!! note
    If you prefer to use the environment variable you can set it as follows in
    Bash (Linux/macOS):
    ```bash
    export JULIA_NUM_THREADS=4
    ```
    C shell on Linux/macOS, CMD on Windows:
    ```bash
    set JULIA_NUM_THREADS=4
    ```
    Powershell on Windows:
    ```powershell
    $env:JULIA_NUM_THREADS=4
    ```
    Note that this must be done *before* starting Julia.

!!! note
    The number of threads specified with `-t`/`--threads` is propagated to worker processes
    that are spawned using the `-p`/`--procs` or `--machine-file` command line options.
    For example, `julia -p2 -t2` spawns 1 main process with 2 worker processes, and all
    three processes have 2 threads enabled. For more fine grained control over worker
    threads use [`addprocs`](@ref) and pass `-t`/`--threads` as `exeflags`.

### Multiple GC Threads

The Garbage Collector (GC) can use multiple threads. The amount used by default matches the compute
worker threads or can be configured by either the `--gcthreads` command line argument or by using the
[`JULIA_NUM_GC_THREADS`](@ref JULIA_NUM_GC_THREADS) environment variable.

!!! compat "Julia 1.10"
    The `--gcthreads` command line argument requires at least Julia 1.10.

For more details about garbage collection configuration and performance tuning, see [Memory Management and Garbage Collection](@ref man-memory-management).

## [Parallel work with `Tasks`](@id man-tasks-module)

Julia's unit of concurrent work is the [`Task`](@ref), not the thread. The runtime runs tasks
on a pool of threads, and a task can move to another thread whenever it yields (see
[Task Migration](@ref man-task-migration)). The [`Tasks`](@ref Base.Tasks) module holds the
tools for working at that level. None of them expose which thread a task is running on, so
code written with them keeps working however many threads Julia has.

### Starting tasks and waiting for them

[`Tasks.@spawn`](@ref Threads.@spawn) runs an expression in a new task. Wrap the code that
starts tasks in a [`@sync`](@ref) block, which waits for every task that `@spawn` starts
within it, and rethrows any of their errors in a [`CompositeException`](@ref):

```julia
@sync for i in eachindex(results)
    Tasks.@spawn results[i] = compute(i)
end
```

To use a task's result, [`fetch`](@ref) it. Fetching waits for the task to finish:

```jldoctest
julia> t = Tasks.@spawn sum(abs2, 1:100);

julia> fetch(t)
338350
```

[`Tasks.spawn`](@ref) is the function form of `@spawn`, which can also set the stack size.
`@sync` only sees the `@spawn` calls written inside its block, so it does not wait for tasks
from `Tasks.spawn`. Wait for those yourself, with [`fetch`](@ref) or [`waitall`](@ref).

### Parallel loops

[`Tasks.map`](@ref) computes `[f(x) for x in itr]` in parallel, [`Tasks.foreach`](@ref)
calls `f(x)` for each element in parallel without collecting results, and
[`Tasks.mapreduce`](@ref) combines the results with an associative operator. They are the
function forms of [`Threads.@threads`](@ref) loops and comprehensions. By default, they
split the elements into one contiguous chunk per available thread:

```jldoctest
julia> Tasks.map(x -> x^2, 1:5)
5-element Vector{Int64}:
  1
  4
  9
 16
 25
```

The calls can run at the same time. If they write to the same variable without
synchronization, the result is a data race. The concept of a data race is elaborated on in
["Communication and data races between threads"](@ref man-communication-and-data-races). For
now, just know that a data race can give wrong results and dangerous errors. For example,
this sum is wrong, and most likely different each time it runs:

```julia-repl
julia> function sum_bad(a)
           s = 0
           Tasks.foreach(a) do i
               s += i
           end
           s
       end
sum_bad (generic function with 1 method)

julia> sum_bad(1:1_000_000)
70140554652
```

Instead, give each task its own accumulator and combine the per-task results at the end.
`Tasks.mapreduce` does that:

```jldoctest
julia> sum_good(a) = Tasks.mapreduce(identity, +, a; init=0)
sum_good (generic function with 1 method)

julia> sum_good(1:1_000_000)
500000500000

julia> sum_good(Int[])
0
```

Tasks can also update shared state safely with [locks](@ref man-using-locks) or
[atomic operations](@ref man-atomic-operations).

!!! warning
    Do not keep per-thread state in an array indexed by [`Threads.threadid`](@ref), such as
    `buffers[Threads.threadid()]`. Several tasks can run on the same thread one after another
    and interleave at yield points, and a task can change thread when it yields. Also, thread
    ids are not limited to `1:Threads.nthreads()` when Julia has interactive threads. Reduce
    with `Tasks.mapreduce`, or give each task its own state with [`OncePerTask`](@ref).

[`OncePerTask`](@ref) creates a value the first time it is called in each task, which suits
scratch buffers. The values can't be collected afterwards, so use it for scratch space, not
for results:

```julia
scratch = OncePerTask(() -> Vector{Float64}(undef, 1000))
Tasks.foreach(inputs) do x
    buf = scratch()  # this task's buffer
    process!(buf, x)
end
```

All three loop functions accept `ntasks` and `threadpool`. The default `ntasks` is
[`Tasks.poolsize`](@ref), the number of threads that spawned tasks can run on. When some
elements take much longer than others, the slowest chunk sets the run time, so pass a
larger `ntasks` to spread the work more evenly at a higher cost per task. An iterable that
is not an array is collected first, unless its length is unknown. Then `Tasks.foreach` has
each task take the next element from a shared [`Channel`](@ref), which balances uneven work
at a higher cost per element.

### [Moving code from `Threads` to `Tasks`](@id man-tasks-migration)

Nothing in `Threads` is deprecated, so existing code keeps working. These are the common
patterns and their `Tasks` forms:

| Instead of | Use |
|:-----------|:----|
| `Threads.@spawn expr` | `Tasks.@spawn expr` (the same macro) |
| `@async expr` | `Tasks.@spawn expr`, unless the task must stay on the current thread |
| `t = Task(f); t.sticky = false; schedule(t)` | `Tasks.spawn(f)` |
| `Threads.@threads for x in xs ... end` | `Tasks.foreach(x -> ..., xs)` |
| `Threads.@threads [f(x) for x in xs]` | `Tasks.map(f, xs)` |
| per-thread accumulators, `acc[Threads.threadid()] += ...` | `Tasks.mapreduce(f, op, xs; init)` |
| per-thread scratch buffers, `bufs[Threads.threadid()]` | [`OncePerTask`](@ref) |
| `Threads.nthreads()` or `Threads.threadpoolsize()` to size work | `Tasks.poolsize()` |
| `Threads.Condition` | `Tasks.Condition` (the same type) |

Keep `Threads.@threads :static` for loops that need exactly one task per thread. Atomics,
[`@threadcall`](@ref) and the thread ids themselves stay in `Threads`, since they are about
threads rather than tasks.

## [Threadpools](@id man-threadpools)

When a program's threads are busy with many tasks to run, tasks may experience
delays which may negatively affect the responsiveness and interactivity of the
program. To address this, you can specify that a task is interactive when you
spawn it:

```julia
Tasks.spawn(f; threadpool=:interactive)
Tasks.@spawn :interactive f()
```

Interactive tasks should avoid performing high latency operations, and if they
are long duration tasks, should yield frequently.

By default Julia starts with one interactive thread reserved to run interactive tasks, but that number can
be controlled with:

```bash
$ julia --threads 3,1
julia> Threads.nthreads(:interactive)
1

$ julia --threads 3,0
julia> Threads.nthreads(:interactive)
0
```

The environment variable [`JULIA_NUM_THREADS`](@ref JULIA_NUM_THREADS) can also be used similarly:
```bash
export JULIA_NUM_THREADS=3,1
```

This starts Julia with 3 threads in the `:default` threadpool and 1 thread in
the `:interactive` threadpool:

```julia-repl
julia> using Base.Threads

julia> nthreadpools()
2

julia> threadpool() # the main thread is in the interactive thread pool
:interactive

julia> nthreads(:default)
3

julia> nthreads(:interactive)
1

julia> nthreads()
3
```
!!! note
    Explicitly asking for 1 thread by doing `-t1` or `JULIA_NUM_THREADS=1` does not add an interactive thread.

!!! note
    The zero-argument version of `nthreads` returns the number of threads
    in the default pool.

!!! note
    Depending on whether Julia has been started with interactive threads,
    the main thread is either in the default or interactive thread pool.

Either or both numbers can be replaced with the word `auto`, which causes
Julia to choose a reasonable default.

## The `@threads` Macro

[`Threads.@threads`](@ref) is a loop macro that predates [`Tasks.foreach`](@ref). It goes in
front of a `for` loop or an array comprehension, splits the iterations into one chunk per
thread of the `:default` threadpool, and waits for all of them:

```julia-repl
julia> a = zeros(10);

julia> Threads.@threads for i = 1:10
           a[i] = i^2
       end
```

The default `:dynamic` schedule works like `Tasks.foreach` on an array, and the `:greedy`
schedule like `Tasks.foreach` on an iterable of unknown length. The `:static` schedule
pins one task to each thread. It exists for code written before Julia 1.3, cannot be nested,
and should not be used in new code. The data-race rules described in
[Parallel work with `Tasks`](@ref man-tasks-module) apply to the loop body in the same way.

Note that [`Threads.@threads`](@ref) does not have an optional reduction parameter like [`@distributed`](@ref).
Use [`Tasks.mapreduce`](@ref) instead, as shown in that section.

## [Communication and data-races between threads](@id man-communication-and-data-races)

Although Julia's threads can communicate through shared memory, it is notoriously difficult to write correct and data-race free multi-threaded code. Julia's
[`Channel`](@ref)s are thread-safe and may be used to communicate safely. There are also sections below that explain how to use [locks](@ref man-using-locks) and [atomics](@ref man-atomic-operations) to avoid data-races.

In certain cases, Julia is able to detect safety violations, in particular in regards to deadlocks or other known-unsafe operations such as yielding
to the currently running task. In these cases, a [`ConcurrencyViolationError`](@ref) is thrown.

### Data-race freedom

You are entirely responsible for ensuring that your program is data-race free,
and nothing promised here can be assumed if you do not observe that
requirement. The observed results may be highly unintuitive.

If data-races are introduced, Julia is not memory safe. **Be very
careful about reading _any_ data if another thread might write to it, as it could result in segmentation faults or worse**. Below are a couple of unsafe ways to access global variables from different threads:
```julia
Thread 1:
global b = false
global a = rand()
global b = true

Thread 2:
while !b; end
bad_read1(a) # it is NOT safe to access `a` here!

Thread 3:
while !@isdefined(a); end
bad_read2(a) # it is NOT safe to access `a` here
```

### [Using locks to avoid data-races](@id man-using-locks)
An important tool for avoiding data races, and writing thread-safe code in general, is the concept of a "lock". A lock can be locked and unlocked. If a thread has locked a lock, and not unlocked it, it is said to "hold" the lock. If there is only one lock, and we write code that requires holding the lock to access some data, we can ensure that multiple threads will never access the same data simultaneously.

Note that the link between a lock and a variable is made by the programmer, and not the program. A helper-type [`Base.Lockable`](@ref) exists that helps you associate a lock and a value. This is often more safe than keeping track yourself, and is detailed under [Using Base.Lockable to associate a lock and a value](@ref man-lockable).

For example, we can create a lock `my_lock`, and lock it while we mutate a variable `my_variable`. This is done most simply with the `@lock` macro:

```julia-repl
julia> my_lock = ReentrantLock();

julia> my_variable = [1, 2, 3];

julia> @lock my_lock my_variable[1] = 100
100
```

By using a similar pattern with the same lock and variable, but on another thread, the operations are free from data-races.

We could have performed the operation above with the functional version of `lock`, in the following two ways:
```julia-repl
julia> lock(my_lock) do
           my_variable[1] = 100
       end
100

julia> begin
           lock(my_lock)
           try
               my_variable[1] = 100
           finally
               unlock(my_lock)
           end
       end
100
```

All three options are equivalent. Note how the final version requires an explicit `try`-block to ensure that the lock is always unlocked, whereas the first two versions do this internally. One should always use the lock pattern above when changing data (such as assigning
to a global or closure variable) accessed by other threads. Failing to do this could have unforeseen and serious consequences.

#### [Using Base.Lockable to associate a lock and a value](@id man-lockable)
As mentioned in the previous section, the helper-type [`Base.Lockable`](@ref) can be used to programmatically ensure the association between a lock and a value. This is generally recommended, as it is both less prone to error and more readable for others compared to having the association only by convention.

Any object can be wrapped in `Base.Lockable`:
```julia-repl
julia> my_array = [];

julia> my_locked_array = Base.Lockable(my_array);
```

If the lock is held, the underlying object can be accessed with the empty indexing notation:
```julia-repl
julia> begin
           lock(my_locked_array)
           try
               push!(my_locked_array[], 1)
           finally
               unlock(my_locked_array)
           end
       end
1-element Vector{Any}:
 1
```

It is usually easier and safer to pass a function as the first argument to `lock`. The function is applied to the unlocked object, and the locking/unlocking is handled automatically:
```julia-repl
julia> lock(x -> push!(x, 2), my_locked_array);

julia> lock(display, my_locked_array)
2-element Vector{Any}:
 1
 2

julia> lock(my_locked_array) do x
           x[1] = π
           display(x)
       end
2-element Vector{Any}:
 π = 3.1415926535897...
 2
```

### [Atomic Operations](@id man-atomic-operations)

Julia supports accessing and modifying values *atomically*, that is, in a thread-safe way to avoid
[race conditions](https://en.wikipedia.org/wiki/Race_condition). A value (which must be of a primitive
type) can be wrapped as [`Threads.Atomic`](@ref) to indicate it must be accessed in this way.
Here we can see an example using the [`Threads.atomic_add!`](@ref) function; the
[`@atomic` reference interface](@ref man-atomic-reference) described below is now preferred for
new code:

```julia-repl
julia> i = Threads.Atomic{Int}(0);

julia> ids = zeros(4);

julia> old_is = zeros(4);

julia> Threads.@threads for id in 1:4
           old_is[id] = Threads.atomic_add!(i, id)
           ids[id] = id
       end

julia> old_is
4-element Vector{Float64}:
 0.0
 1.0
 7.0
 3.0

julia> i[]
 10

julia> ids
4-element Vector{Float64}:
 1.0
 2.0
 3.0
 4.0
```

Had we tried to do the addition without the atomic tag, we might have gotten the
wrong answer due to a race condition. An example of what would happen if we didn't
avoid the race:

```julia-repl
julia> using Base.Threads

julia> Threads.nthreads()
4

julia> acc = Ref(0)
Base.RefValue{Int64}(0)

julia> @threads for i in 1:1000
          acc[] += 1
       end

julia> acc[]
926

julia> acc = Atomic{Int64}(0)
Atomic{Int64}(0)

julia> @threads for i in 1:1000
          atomic_add!(acc, 1)
       end

julia> acc[]
1000
```

#### [The `@atomic` reference interface](@id man-atomic-reference)

While the [`Threads.atomic_add!`](@ref) family of functions shown above is still supported, the
recommended interface for a single atomic location is the reference form of the
[`@atomic`](@ref Base.@atomic), [`@atomicswap`](@ref Base.@atomicswap),
[`@atomicreplace`](@ref Base.@atomicreplace), and [`@atomiconce`](@ref Base.@atomiconce) macros. It
spells out each operation explicitly, makes read-modify-write updates such as `a[] += 1`
unambiguously atomic (rather than silently racy), and lets the memory ordering be given as an
optional first argument (defaulting to `:sequentially_consistent`):

```julia-repl
julia> a = Threads.Atomic{Int}(0)
Base.Threads.Atomic{Int64}(0)

julia> @atomic a[] = 10          # atomic store
10

julia> @atomic a[]               # atomic load
10

julia> @atomic :monotonic a[]    # atomic load with an explicit memory ordering
10

julia> @atomic a[] += 1          # atomic read-modify-write, returns the new value
11

julia> @atomicswap a[] = 0       # atomic exchange, returns the old value
11

julia> @atomicreplace a[] 0 => 5 # atomic compare-and-swap
(old = 0, success = true)
```

The same macros also operate on the elements of an [`AtomicMemory`](@ref) and on `@atomic` struct
fields (see [Per-field atomics](@ref man-atomics) below), so the same syntax covers scalars,
arrays, and fields.

The [`Threads.Atomic`](@ref) type is a standalone, [`Ref`](@ref)-like atomic cell. Like `Ref`, it
is a useful building block and is not going to be removed, but an `@atomic` field of a mutable
struct (see [Per-field atomics](@ref man-atomics) below) is usually preferable when you have the
choice, since it avoids the extra indirection.

The `Threads.atomic_*` functions predate these macros and still work, but the macros are the
recommended way to operate on an atomic cell because they read more clearly and let you choose the
memory ordering. The table below shows how to translate them. Note that the `atomic_*` functions
return the **old** value, whereas `@atomic a[] op= v` returns the **new** value and
`@atomic a[] op v` returns an `old => new` pair (use `.first`/`.second` to recover the individual
values):

| Legacy call | `@atomic` equivalent |
|:--- |:--- |
| `atomic_add!(a, v)` | `@atomic a[] += v` |
| `atomic_sub!(a, v)` | `@atomic a[] -= v` |
| `atomic_and!(a, v)` | `@atomic a[] &= v` |
| `atomic_or!(a, v)` | `@atomic a[] \|= v` |
| `atomic_xor!(a, v)` | `@atomic a[] ⊻= v` |
| `atomic_max!(a, v)` | `@atomic a[] max v` |
| `atomic_min!(a, v)` | `@atomic a[] min v` |
| `atomic_xchg!(a, v)` | `@atomicswap a[] = v` |
| `atomic_cas!(a, cmp, new)` | `@atomicreplace a[] cmp => new` |

Storing with the plain `a[] = v` form on a `Threads.Atomic` is deprecated (because uses such as
`a[] += 1` look atomic but are not); use `@atomic a[] = v` instead.

!!! compat "Julia 1.14"
    The reference form of the `@atomic` macros on `Threads.Atomic` requires at least Julia 1.14.


#### [Per-field atomics](@id man-atomics)

We can also use atomics on a more granular level using the [`@atomic`](@ref
Base.@atomic), [`@atomicswap`](@ref Base.@atomicswap),
[`@atomicreplace`](@ref Base.@atomicreplace) macros, and
[`@atomiconce`](@ref Base.@atomiconce) macros.

Specific details of the memory model and other details of the design are written
in the [Julia Atomics
Manifesto](https://gist.github.com/vtjnash/11b0031f2e2a66c9c24d33e810b34ec0),
which will later be published formally.

Any field in a struct declaration can be decorated with `@atomic`, and then any
write must be marked with `@atomic` also, and must use one of the defined atomic
orderings (`:monotonic`, `:acquire`, `:release`, `:acquire_release`, or
`:sequentially_consistent`). Any read of an atomic field can also be annotated
with an atomic ordering constraint, or will be done with monotonic (relaxed)
ordering if unspecified.

!!! compat "Julia 1.7"
    Per-field atomics requires at least Julia 1.7.


## Side effects and mutable function arguments

When using multi-threading we have to be careful when using functions that are not
[pure](https://en.wikipedia.org/wiki/Pure_function) as we might get a wrong answer.
For instance functions that have a
[name ending with `!`](@ref bang-convention)
by convention modify their arguments and thus are not pure.


## @threadcall

External libraries, such as those called via [`ccall`](@ref), pose a problem for
Julia's task-based I/O mechanism.
If a C library performs a blocking operation, that prevents the Julia scheduler
from executing any other tasks until the call returns.
(Exceptions are calls into custom C code that call back into Julia, which may then
yield, or C code that calls `jl_yield()`, the C equivalent of [`yield`](@ref).)

The [`@threadcall`](@ref) macro provides a way to avoid stalling execution in such
a scenario.
It schedules a C function for execution in a separate thread. A threadpool with a
default size of 4 is used for this. The size of the threadpool is controlled via environment variable
`UV_THREADPOOL_SIZE`. While waiting for a free thread, and during function execution once a thread
is available, the requesting task (on the main Julia event loop) yields to other tasks. Note that
`@threadcall` does not return until the execution is complete. From a user point of view, it is
therefore a blocking call like other Julia APIs.

It is very important that the called function does not call back into Julia, as it will segfault.

`@threadcall` may be removed/changed in future versions of Julia.

## Caveats

At this time, most operations in the Julia runtime and standard libraries
can be used in a thread-safe manner, if the user code is data-race free.
However, in some areas work on stabilizing thread support is ongoing.
Multi-threaded programming has many inherent difficulties, and if a program
using threads exhibits unusual or undesirable behavior (e.g. crashes or
mysterious results), thread interactions should typically be suspected first.

There are a few specific limitations and warnings to be aware of when using
threads in Julia:

  * Base collection types require manual locking if used simultaneously by
    multiple threads where at least one thread modifies the collection
    (common examples include `push!` on arrays, or inserting
    items into a `Dict`).
  * The schedule used by [`@spawn`](@ref Threads.@spawn) is nondeterministic and should not be relied on.
  * Compute-bound, non-memory-allocating tasks can prevent garbage collection from
    running in other threads that are allocating memory. In these cases it may
    be necessary to insert a manual call to `GC.safepoint()` to allow GC to run.
    This limitation will be removed in the future.
  * Avoid running top-level operations, e.g. `include`, or `eval` of type,
    method, and module definitions in parallel.
  * Be aware that finalizers registered by a library may break if threads are enabled.
    This may require some transitional work across the ecosystem before threading
    can be widely adopted with confidence. See the section on
    [the safe use of finalizers](@ref man-finalizers) for further details.

## [Task Migration](@id man-task-migration)

After a task starts running on a certain thread it may move to a different thread if the task yields.

Such tasks may have been started with [`@spawn`](@ref Threads.@spawn) or [`@threads`](@ref Threads.@threads),
although the `:static` schedule option for `@threads` does freeze the threadid.

This means that in most cases [`threadid()`](@ref Threads.threadid) should not be treated as constant within a task,
and therefore should not be used to index into a vector of buffers or stateful objects.

!!! compat "Julia 1.7"
    Task migration was introduced in Julia 1.7. Before this tasks always remained on the same thread that they were
    started on.

## [Safe use of Finalizers](@id man-finalizers)

Because finalizers can interrupt any code, they must be very careful in how
they interact with any global state. Unfortunately, the main reason that
finalizers are used is to update global state (a pure function is generally
rather pointless as a finalizer). This leads us to a bit of a conundrum.
There are a few approaches to dealing with this problem:

1. When single-threaded, code could call the internal `jl_gc_enable_finalizers`
   C function to prevent finalizers from being scheduled
   inside a critical region. Internally, this is used inside some functions (such
   as our C locks) to prevent recursion when doing certain operations (incremental
   package loading, codegen, etc.). The combination of a lock and this flag
   can be used to make finalizers safe.

2. A second strategy, employed by Base in a couple places, is to explicitly
   delay a finalizer until it may be able to acquire its lock non-recursively.
   The following example demonstrates how this strategy could be applied to
   `Distributed.finalize_ref`:

   ```julia
   function finalize_ref(r::AbstractRemoteRef)
       if r.where > 0 # Check if the finalizer is already run
           if islocked(client_refs) || !trylock(client_refs)
               # delay finalizer for later if we aren't free to acquire the lock
               finalizer(finalize_ref, r)
               return nothing
           end
           try # `lock` should always be followed by `try`
               if r.where > 0 # Must check again here
                   # Do actual cleanup here
                   r.where = 0
               end
           finally
               unlock(client_refs)
           end
       end
       nothing
   end
   ```

3. A related third strategy is to use a yield-free queue. We don't currently
   have a lock-free queue implemented in Base, but
   `Base.IntrusiveLinkedListSynchronized{T}` is suitable. This can frequently be a
   good strategy to use for code with event loops. For example, this strategy is
   employed by `Gtk.jl` to manage lifetime ref-counting. In this approach, we
   don't do any explicit work inside the `finalizer`, and instead add it to a queue
   to run at a safer time. In fact, Julia's task scheduler already uses this, so
   defining the finalizer as `x -> @spawn do_cleanup(x)` is one example of this
   approach. Note however that this doesn't control which thread `do_cleanup`
   runs on, so `do_cleanup` would still need to acquire a lock. That
   doesn't need to be true if you implement your own queue, as you can explicitly
   only drain that queue from your thread.
