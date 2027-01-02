# The daily outage report

The Cloud Run Job `weatherbot-outage-report` runs `weatherbot outage-report --send`
every morning and mails one report. The code is
`ingest/weatherbot_ingest/outage_report.py`; the mail setup is in
[gmail-report-setup.md](gmail-report-setup.md).

## What it reports

**Sensors, every day.** For each active, reliable sensor over the last 24 hours:
gaps of more than 15 minutes between readings, sensors that are offline now, and
the share of expected readings that arrived.

**The best-estimate layer, only when something is wrong.** The read tools answer
the house's outdoor weather from the best-estimate layer (schema `best`), which a
separate job builds: an hourly run at about 25 past extends it, and a nightly run
rebuilds it and refits its models. The report adds a section, and changes its
subject line, when one of these holds:

| Fault | Rule | Why this rule |
|---|---|---|
| The layer is behind | The newest hour it holds ended more than 2 h 15 min ago. | A healthy layer is at most 1 h 25 min behind. One missed hourly run leaves it exactly 2 h behind when the report runs on the hour, and a run that the next one makes good is not worth a warning; two missed runs are. |
| The nightly rebuild did not complete | `rebuilt_at` is more than 26 hours old, or was never set. | A rebuild commits nothing when one of its own checks fails, so a failed rebuild and a rebuild that never ran look the same: the time does not advance. |
| Current conditions are short of rows | `best.current` lacks one of the nine metrics it has returned since it was built. | `latest_observation` takes a metric from the layer only when the layer has a row for it. |
| The layer cannot be read | Any error while reading the three things above. | The sensor report must still go out, and the read tools read the same tables. |

**The morning's looks for fog, only when one is missing.** A separate job looks for
fog at the house every morning and posts an entry for each look to
`fcst.fog_look_inbox`. Two of the looks are due before sunrise every day, and each
posts an entry even when it was skipped or failed. So no entry at all from one of
them by report time means the job did not report, and the report adds a section and
changes its subject line. A skipped or failed look is not a missing one. A look
that was never heard of is taken to be unused. Before 7:30 AM local, when the
looks may still be on their way, a run judges the day before. If the record cannot
be read, the report says so and still goes out.

On a healthy day the report says nothing about the layer or the looks, and reads
exactly as it did before these checks existed. A test holds it to that, character
for character.

## What the read tools do while the layer is behind

The tools keep answering. They find the layer's reach from the hours it holds, not
from its state row, and treat the time past its newest hour as follows. This is
read from the tool statements in `agent/toolbox.yaml` and the layer's functions,
and was checked on the evaluation copy by removing the layer's last hours inside
a transaction that was rolled back.

| Tool | The sensor is reporting | The sensor is silent in those hours |
|---|---|---|
| `latest_observation` | The sensor's own latest reading, with the corrections in force. The layer's hours are not used, so nothing changes. | The layer's newest hour stands in as the estimate only if it began between one and three hours ago. Once the newest hour ended more than two hours ago there is none: `value` is null, `basis` is "none", `sensor_offline` is true, and `observed_at` is when the sensor last reported. |
| `summarize_period` | The hours past the layer are read from the house's readings one by one: the possible range, the corrections in force, still air judged at each reading. They count as measured or corrected hours. | Those hours have no value. The lowest, highest and average come from the rest of the window, and `hours_with_values` and `hours_missing` say how it divides. Past an hour and a half without a value the row says so where it cannot be missed: `basis` is "partial", `partial` is true and `coverage` gives the sentence. |
| `observations_in_range` | The same readings as points, or as buckets made from them on a chart call. | No points: the series stops where the sensor stopped. The summary row carries the same `hours_with_values`, `hours_missing`, `partial` and `coverage` as `summarize_period`, from the same statistics, so the two agree. |
| `rain_total` | The gauge's own steps, counted as measured. | Those hours add nothing to the total, `hours_missing` counts them, and `gauge_offline` is true. `basis` is the layer's own, so it is never "measured" over hours nobody measured. Past an hour and a half without a value `partial` is true and `coverage` says the total is a floor. |

With a healthy layer the right-hand column does not arise: an hour in which a
sensor is silent is estimated from nearby stations within the hour.

**The hour and a half.** A figure is called partial when more than 1.5 hours of
its window have no value. A healthy layer can leave up to about 1 h 25 min
without one, at the end of a window that reaches the present while a sensor is
silent: the hour still being built. That state already has its own warning (the
sensor is offline), so it is allowed. Two missing hours are not, because a
day's high can sit in two afternoon hours. Zero would be too strict for rain:
one unknown hour in a month would turn the month's total into a floor. The
assistant says a partial figure covers only part of the period, and gives a
partial rain total as "at least"; when nothing is missing its answers are as
they were. The same number is in all three statements and must stay in step.

**While the nightly rebuild is overdue** and the hourly run still works, the
layer keeps growing with the corrections and models the last rebuild stored.
Sensor faults are looked for only in the rebuild, so one that began since then
is not caught, and estimates rest on the older fit.

**If `best.current` lacks a row for a metric**, `latest_observation` returns that
sensor's own latest reading, as it does for sensors outside the layer: without
the layer's corrections, and without its estimate when the sensor is offline.

## Trying it

```bash
cd ingest
uv run python -m unittest discover -s tests -v   # no database needed
source ../infra/env.sh
uv run weatherbot outage-report                  # prints the report, sends nothing
```

Pointing the same dry run at the evaluation copy (`SQL_DB_NAME=weatherbot_eval`)
shows the layer section, because that copy's layer stops at the moment it was
seeded. Never make the production layer stale to try the report.
