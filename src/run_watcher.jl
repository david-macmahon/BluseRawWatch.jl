"""
    run_watcher(args...)

This is primarily a function that uses `INotify.DirWatcher` to watch for the
creation and deletion of `*.0000.raw` files in/under one or more top level
directories.  If no arguments are passed, the `ARGS` Vector is used.

When a new `*.0000.raw` file is created, it gets added a node-specifc redis
set that is indexed as "bluse_raw_watch:\$hostname".  The value added to the
set is a string containing the full pathname of the added file.

When a `*.0000.raw` file is deleted, the full pathname of the deleted file
will be removed from the Redis set.

`run_watcher` also subscribes to the `bfr5_generated` Redis channel, on which
BluseBeamformerRecipes' bfr5_generator publishes the full path of each newly
completed bfr5 file.  Each such file is copied into the local recipe staging
directory (`BLUSE_BFR5_STAGE_DIR`, default `/dev/shm/bluse-stage/bfr5`,
keeping `BLUSE_BFR5_KEEP`, default 5, newest recipes) so that seticore execs
can use a `--recipe_dir` served from local (e.g. tmpfs) storage rather than
reading the recipe over NFS.

This is a long running function.  It never returns until interrupted by
Ctrl-C.  It is intended to be used from the command line by:

```sh
julia --project=BLUSE_RAW_WATCH_DIR -e 'using BluseRawWatch; run_watcher()' -- DIR [DIR...]
```
"""
function run_watcher(args...)
    if isempty(args)
        args = ARGS
        if isempty(args)
            error("no directory given")
        end
    end
    dirs = args

    redishost = get(ENV, "REDISHOST", "redishost")
    redis = Redis.RedisConnection(host=redishost)
    key = rediskey()

    # Remove all stale members from redis set
    remove_stale_entries(redis)

    # Subscribe to the bfr5_generated channel: each message is the full path
    # of a newly completed bfr5 file (published by BluseBeamformerRecipes'
    # bfr5_generator).  Copying each one into the local staging directory
    # (BLUSE_BFR5_STAGE_DIR, default /dev/shm/bluse-stage/bfr5) lets seticore
    # execs use a --recipe_dir served from tmpfs instead of NFS.
    sub = open_subscription(redis)
    subscribe(sub, BFR5_CHANNEL, bfr5_callback)
    @info "subscribed to $BFR5_CHANNEL for recipe staging"

    @info "watching $(join(dirs, " "))"
    dw = INotify.DirWatcher(dirwatcher_callback, dirs, INotify.CREATE|INotify.DELETE; redis=redis, key=key)

    Base.exit_on_sigint(false)
    try
        wait(dw.task[])
    catch e
        e isa InterruptException || rethrow()
    finally
        close(dw)
        disconnect(sub)
        disconnect(redis)
    end
end
