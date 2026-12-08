module BluseRawWatch

export rediskey, dirwatcher_callback, run_watcher, stage_recipe,
    stage_target, BFR5_CHANNEL

using Redis
using INotify

include("run_watcher.jl")

function rediskey()
    hostname = split(gethostname(), '.')[1]
    "bluse_raw_watch:$hostname"
end

"""
    remove_stale_entries(redis)

Remove all stale members from redis set (i.e. entries whose files no longer
exist).
"""
function remove_stale_entries(redis)
    key = rediskey()
    files = smembers(redis, key)
    for f in files
        if !isfile(f)
            @info "removing stale entry $f"
            srem(redis, key, f)
        end
    end
end

function dirwatcher_callback(dir_event_name; redis, key)
    try
        dir, event, name = dir_event_name
        # Ignore events for files that don't end with ".0000.raw"
        endswith(name, ".0000.raw") || return
        path = joinpath(dir, name)
        if INotify.iscreate(event)
            @info "adding $path to $key"
            sadd(redis, key, path)
        elseif INotify.isdelete(event)
            @info "removing $path from $key"
            srem(redis, key, path)
        end
    catch
        for (exc, bt) in Base.catch_stack()
            showerror(stderr, exc, bt)
            println(stderr)
        end
    end
end

# Channel on which BluseBeamformerRecipes' bfr5_generator publishes the full
# path of each newly completed bfr5 file (see notify_bfr5! there).  Must
# match BFR5_CHANNEL in BluseBeamformerRecipes.
const BFR5_CHANNEL = "bfr5_generated"

# Local directory (ideally tmpfs or other non-NFS local storage) into which
# newly generated bfr5 files are copied so that seticore execs can use a
# --recipe_dir that avoids NFS reads:
stage_dir() = get(ENV, "BLUSE_BFR5_STAGE_DIR", "/dev/shm/bluse-stage/bfr5")

# Number of staged recipes to keep (older ones are pruned):
stage_keep() = parse(Int, get(ENV, "BLUSE_BFR5_KEEP", "5"))

"""
    stage_recipe(path; destdir=stage_dir(), keep=stage_keep())

Copy the bfr5 file `path` into the local staging directory `destdir`,
staging to a temp name and renaming atomically so that a concurrent reader
(i.e. a seticore exec) never sees a partial copy.  Afterwards `destdir` is
pruned, deleting leftover temp files and the oldest staged recipes beyond
the newest `keep`.  Returns the staged path.
"""
function stage_recipe(path; destdir=stage_dir(), keep=stage_keep())
    isfile(path) || error("no such file: \"$path\"")
    mkpath(destdir)
    final = joinpath(destdir, basename(path))
    tmp = joinpath(destdir, basename(path) * ".tmp.$(getpid())")
    try
        cp(path, tmp; force=true)
        mv(tmp, final; force=true)
    catch
        rm(tmp; force=true)
        rethrow()
    end
    prune_staged(destdir; keep=keep)
    return final
end

"""
    prune_staged(destdir; keep=stage_keep())

Delete leftover `.tmp.<pid>` temp files (only this process creates them and
their renames are atomic, so any leftover is stale) and the oldest staged
recipes beyond the newest `keep` in `destdir`.
"""
function prune_staged(destdir; keep=stage_keep())
    files = filter(isfile, joinpath.(destdir, readdir(destdir)))
    for f in files
        occursin(".tmp.", basename(f)) && rm(f; force=true)
    end
    files = filter(f -> !occursin(".tmp.", basename(f)), files)
    sort!(files; by=mtime, rev=true)
    for f in files[keep+1:end]
        @info "pruning old staged recipe $f"
        rm(f; force=true)
    end
    nothing
end

"""
    stage_target(message, hostname)

Parse a `BFR5_CHANNEL` message — `<path>` optionally followed by a space and
a comma-separated list of host names — and return the path of the file to
stage if `hostname` should stage it, or `nothing` if it should skip staging
(i.e. a host list is present and `hostname` is not in it).  A message
without a host list is staged on every host.
"""
function stage_target(message, hostname)
    parts = split(strip(message))
    isempty(parts) && return nothing
    path = String(parts[1])
    length(parts) < 2 && return path
    hostname in split(parts[2], ',') || return nothing
    return path
end

# Subscription callback for BFR5_CHANNEL messages.  Errors are logged here
# and never propagate to the subscription loop: a failed staging degrades to
# the analyzer's NFS recipe fallback and must never take down the watcher.
function bfr5_callback(message)
    host = split(gethostname(), '.')[1]
    path = stage_target(message, host)
    if path === nothing
        @debug "skipping recipe staging; $host not in the host list" message
        return
    end
    @info "got bfr5 notification" path
    try
        staged = stage_recipe(path)
        @info "staged recipe copy" staged
    catch err
        @warn "recipe staging failed; the analyzer will fall back to the " *
              "NFS recipe" path error=sprint(showerror, err)
    end
end

end # module BluseRawWatch
