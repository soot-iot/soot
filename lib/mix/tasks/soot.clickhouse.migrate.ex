defmodule Mix.Tasks.Soot.Clickhouse.Migrate do
  @shortdoc "ClickHouse: the telemetry tables, then the segments on top of them"

  @moduledoc """
  Bring ClickHouse in line with the application's telemetry streams and
  segments, in the order they depend on each other:

      mix soot.clickhouse.migrate
      mix soot.clickhouse.migrate --dry-run

  It runs

    1. `mix soot_telemetry.migrate`: the tables of the streams listed
       under `config :soot_telemetry, streams:` (created, or columns
       and TTL added);
    2. `mix soot_segments.migrate`: the tables and materialized views of
       the segments listed under `config :soot_segments, segments:`,
       which read from those tables. A newly created segment is
       backfilled from the rows already in its stream's table.

  Both are safe to run again and report `up to date` when there is
  nothing to do, so this is the one command to run after changing a
  stream or a segment. Each task has more options of its own
  (`--stream`, `--segment`, `--drop-old-views`, ...); see their `mix
  help`. Postgres migrations are not part of this: `mix ash.migrate`.

  ## Options

    * `--dry-run` — print the statements without running anything.
    * `--database NAME` — qualify table names with this database
      instead of using the connection's.
    * `--no-backfill` — create new segments without rolling up the
      rows already in their source tables.
  """

  use Mix.Task

  @switches [dry_run: :boolean, database: :string, backfill: :boolean]

  @impl Mix.Task
  def run(args) do
    {opts, _} = OptionParser.parse!(args, strict: @switches)

    shared =
      if(opts[:dry_run], do: ["--dry-run"], else: []) ++
        if(opts[:database], do: ["--database", opts[:database]], else: [])

    Mix.shell().info("==> telemetry streams")
    Mix.Task.run("soot_telemetry.migrate", shared)

    Mix.shell().info("==> segments")

    if SootSegments.segments() == [] do
      Mix.shell().info("none listed under `config :soot_segments, segments: [...]`")
    else
      backfill = if opts[:backfill] == false, do: ["--no-backfill"], else: []
      Mix.Task.run("soot_segments.migrate", shared ++ backfill)
    end
  end
end
