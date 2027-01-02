"""Daily sensor-outage report.

Finds gaps in each active, reliable sensor's readings over a lookback
window and renders a summary. Can print to stdout (dry run) or email via
the Gmail API.

The backyard sensor array periodically loses its RF link to the base
station, leaving multi-hour gaps where no reading was captured. This
report surfaces those outages within a day instead of weeks later.

It also watches the best-estimate layer (schema `best`), which the read
tools answer the outdoor weather from and which a separate job builds.
When that layer is behind, was not rebuilt overnight, or is short of rows,
the report gains a section saying so. On a healthy day it says nothing
about the layer (see "The best-estimate layer" below).

And it watches that the morning's looks for fog were heard of (schema
`fcst`, filled by a separate job): a look from which nothing came gets a
section too, and a normal morning says nothing (see "The morning's looks
for fog" below).

Gmail sending reuses the OAuth2 refresh-token pattern (client id/secret +
refresh token in Secret Manager). See docs/gmail-report-setup.md for the
one-time setup that produces the refresh token.
"""

from __future__ import annotations

import base64
import os
from dataclasses import dataclass
from datetime import date, datetime, time, timedelta, timezone
from email.mime.multipart import MIMEMultipart
from email.mime.text import MIMEText
from zoneinfo import ZoneInfo

from . import secrets
from .db import connect

# A "gap" is any interval between consecutive readings longer than this.
# Normal cadence is ~5 min, so 15 min = 3 missed slots is a real outage,
# not jitter.
GAP_THRESHOLD_MINUTES = 15

# Assumed nominal sampling interval, used to estimate "readings lost".
NOMINAL_INTERVAL_SECONDS = 300

LOCAL_TZ = "America/Los_Angeles"


@dataclass
class Gap:
    sensor_id: str
    display_name: str
    physical_location: str
    start_local: datetime
    end_local: datetime
    minutes: float
    readings_lost: int
    ongoing: bool  # True if this "gap" is the sensor being stale right now


@dataclass
class SensorCoverage:
    display_name: str
    physical_location: str
    readings: int
    pct_of_expected: float
    minutes_behind: float  # how stale the newest reading is, in minutes


def find_gaps(hours_back: int = 24) -> tuple[list[Gap], list[SensorCoverage]]:
    """Return (gaps, coverage) for all active reliable sensors over the window.

    `gaps` are intervals > GAP_THRESHOLD_MINUTES between consecutive
    readings, plus one synthetic "ongoing" gap per sensor whose newest
    reading is already older than the threshold. `coverage` is a per-sensor
    summary line.
    """
    now = datetime.now(timezone.utc)
    since = now - timedelta(hours=hours_back)
    tz = ZoneInfo(LOCAL_TZ)

    gaps: list[Gap] = []
    coverage: list[SensorCoverage] = []

    with connect() as conn:
        cur = conn.cursor()

        # Per-sensor gap detection over the window using LAG.
        cur.execute(
            """
            WITH active AS (
              SELECT sensor_id, display_name, physical_location
                FROM sensors
               WHERE is_active AND reliable
            ),
            r AS (
              SELECT sr.sensor_id, sr.observed_at,
                     lag(sr.observed_at) OVER (
                       PARTITION BY sr.sensor_id ORDER BY sr.observed_at
                     ) AS prev_at
                FROM sensor_readings sr
                JOIN active a ON a.sensor_id = sr.sensor_id
               WHERE sr.observed_at >= %s
                 AND sr.is_estimated = false
            )
            SELECT r.sensor_id, a.display_name, a.physical_location,
                   r.prev_at, r.observed_at,
                   EXTRACT(EPOCH FROM (r.observed_at - r.prev_at)) AS gap_seconds
              FROM r JOIN active a ON a.sensor_id = r.sensor_id
             WHERE r.observed_at - r.prev_at > (%s * interval '1 minute')
             ORDER BY (r.observed_at - r.prev_at) DESC
            """,
            (since, GAP_THRESHOLD_MINUTES),
        )
        for sid, name, loc, prev_at, obs_at, gap_seconds in cur.fetchall():
            minutes = float(gap_seconds) / 60.0
            gaps.append(
                Gap(
                    sensor_id=sid,
                    display_name=name,
                    physical_location=loc,
                    start_local=prev_at.astimezone(tz),
                    end_local=obs_at.astimezone(tz),
                    minutes=minutes,
                    readings_lost=max(int(gap_seconds / NOMINAL_INTERVAL_SECONDS) - 1, 0),
                    ongoing=False,
                )
            )

        # Per-sensor coverage + current staleness.
        cur.execute(
            """
            SELECT a.display_name, a.physical_location,
                   count(sr.*) AS readings,
                   max(sr.observed_at) AS last_at,
                   min(a.first_seen_at) AS first_seen
              FROM sensors a
              LEFT JOIN sensor_readings sr
                     ON sr.sensor_id = a.sensor_id
                    AND sr.observed_at >= %s
                    AND sr.is_estimated = false
             WHERE a.is_active AND a.reliable
             GROUP BY a.display_name, a.physical_location
             ORDER BY a.physical_location, a.display_name
            """,
            (since,),
        )
        for name, loc, readings, last_at, first_seen in cur.fetchall():
            # A sensor that first reported inside the window is only
            # expected to have readings since then; measured against the
            # whole window, a sensor installed two hours ago shows 9%
            # coverage and a warning it has not earned.
            window_start = max(since, first_seen) if first_seen else since
            expected = max(
                (now - window_start).total_seconds() / NOMINAL_INTERVAL_SECONDS, 1
            )
            minutes_behind = (
                (now - last_at).total_seconds() / 60.0 if last_at else float("inf")
            )
            coverage.append(
                SensorCoverage(
                    display_name=name,
                    physical_location=loc,
                    readings=readings or 0,
                    # Capped: a console that reports a little more often
                    # than the nominal interval is fully covered, not 121%.
                    pct_of_expected=round(
                        min((readings or 0) / expected, 1.0) * 100, 1
                    ),
                    minutes_behind=round(minutes_behind, 0),
                )
            )
            # Synthetic "ongoing outage" gap for a currently-stale sensor.
            if last_at and minutes_behind > GAP_THRESHOLD_MINUTES:
                gaps.append(
                    Gap(
                        sensor_id="",
                        display_name=name,
                        physical_location=loc,
                        start_local=last_at.astimezone(tz),
                        end_local=now.astimezone(tz),
                        minutes=minutes_behind,
                        readings_lost=max(
                            int(minutes_behind * 60 / NOMINAL_INTERVAL_SECONDS) - 1, 0
                        ),
                        ongoing=True,
                    )
                )

    return gaps, coverage


# ─── The best-estimate layer ────────────────────────────────────────────
#
# The read tools (latest_observation, summarize_period, observations_in_range,
# rain_total) answer the house's outdoor weather from the best-estimate layer:
# the tables and functions of schema `best`, built by a separate job. An
# hourly run at about 25 past extends the layer to the top of the hour, and a
# nightly run at about 1:45 AM local rebuilds it and refits its models. Each
# run checks what it wrote and commits nothing if a check fails, so a run that
# failed looks the same as a run that never happened: the layer's state row
# (best.build_state, read through best.status) does not advance.
#
# The tools keep answering while the layer is stale; what they do is spelled
# out in the *_MEANWHILE sentences below, which the report prints beside each
# fault. Those sentences describe the tool statements in agent/toolbox.yaml
# and the layer's functions; change them when either changes.

# How far behind the present the end of the layer's newest hour may be. A
# healthy layer is at most 1 h 25 min behind (the run at 25 past covers the
# hour that ended at the top of it), and one missed hourly run makes that
# 2 h 25 min. "About two hours" with a quarter hour to spare: the report runs
# on the hour, when exactly one missed run leaves the layer 2 h 00 min behind,
# and a single run that the next one makes good is not worth a warning.
LAYER_MAX_LAG = timedelta(hours=2, minutes=15)

# How old the last completed nightly rebuild may be: a day, and two hours for
# a rebuild that starts late or runs long. At the 8 AM report a healthy
# rebuild is about six hours old, and one missed night makes it thirty.
LAYER_REBUILD_MAX_AGE = timedelta(hours=26)

# What best.current has returned since it was built: the eight outdoor
# metrics latest_observation takes from it, and the last hour's rain. More
# rows than these are fine; one of these missing is a fault.
LAYER_CURRENT_METRICS = (
    "temperature",
    "humidity",
    "dew_point",
    "feels_like",
    "pressure",
    "wind_speed",
    "wind_gust",
    "wind_direction",
    "rain_last_hour",
)

# What the tools do while the layer is behind. Past the layer's newest hour,
# best.period_stats and best.series read the house's readings one by one
# (possible range, the corrections in force, still air judged per reading),
# and best.rain_window counts the gauge's own steps. An hour past the layer
# in which the sensor is also silent has no estimate: the period functions
# leave it out and count it in hours_missing, and best.current_at, whose
# fallback is a layer hour that began one to three hours ago, returns no
# value (basis "none") for a silent sensor.
LAYER_BEHIND_MEANWHILE = (
    "Until it catches up, answers for those hours come from the house's own "
    "readings. Where an outdoor sensor is also offline there is no estimate "
    "for them: current conditions give no value, and a period's low, high "
    "and average come from the hours that have readings."
)

# The hourly run extends the layer with the corrections and the models that
# the last rebuild stored. Sensor faults are looked for only in the rebuild.
LAYER_REBUILD_MEANWHILE = (
    "The hourly run keeps extending the record with the corrections and "
    "models of that rebuild, so a sensor fault that began since then is not "
    "caught, and estimates rest on the older fit."
)

# latest_observation takes a house sensor's value from the layer only when
# best.current_at has a row for its metric; without one it returns the
# sensor's own latest reading, as it does for every sensor outside the layer.
LAYER_CURRENT_MEANWHILE = (
    "For those, current conditions fall back to the sensor's own latest "
    "reading, without the record's corrections or its estimate when the "
    "sensor is offline."
)


@dataclass
class LayerState:
    """What the report reads about the layer, as of one moment."""

    # End of the newest hour the layer holds for temperature. The read tools
    # take the layer's reach from these rows, not from the state row.
    newest_hour_end: datetime | None
    hourly_computed_at: datetime | None  # when a run last extended the layer
    rebuilt_at: datetime | None  # when a nightly rebuild last completed
    current_metrics: list[str]  # the metrics best.current returns right now


@dataclass
class LayerFault:
    text: str  # what is wrong, as the report says it
    meanwhile: str  # what the read tools do until it is put right


def read_layer_state() -> LayerState:
    """Read the layer's reach, its state row and best.current. Reads only."""
    with connect() as conn:
        cur = conn.cursor()
        cur.execute(
            "SELECT max(hour_start) + interval '1 hour' "
            "FROM best.hourly WHERE metric = 'temperature'"
        )
        row = cur.fetchone()
        newest_hour_end = row[0] if row else None
        cur.execute("SELECT hourly_computed_at, rebuilt_at FROM best.status")
        row = cur.fetchone()
        hourly_computed_at, rebuilt_at = row if row else (None, None)
        cur.execute("SELECT metric FROM best.current")
        current_metrics = sorted(r[0] for r in cur.fetchall())
    return LayerState(
        newest_hour_end=newest_hour_end,
        hourly_computed_at=hourly_computed_at,
        rebuilt_at=rebuilt_at,
        current_metrics=current_metrics,
    )


def _fmt_local(dt: datetime) -> str:
    return dt.astimezone(ZoneInfo(LOCAL_TZ)).strftime("%a %b %-d, %-I:%M %p")


def layer_faults(state: LayerState, now: datetime) -> list[LayerFault]:
    """What is wrong with the layer as of `now`. Empty when all is well."""
    faults: list[LayerFault] = []

    def hours(delta: timedelta) -> str:
        return f"{delta.total_seconds() / 3600:.1f}h"

    if state.newest_hour_end is None:
        faults.append(
            LayerFault("It holds no hours at all.", LAYER_BEHIND_MEANWHILE)
        )
    elif now - state.newest_hour_end > LAYER_MAX_LAG:
        ran = (
            f" The hourly run last wrote {_fmt_local(state.hourly_computed_at)}."
            if state.hourly_computed_at
            else " The hourly run has never written."
        )
        faults.append(
            LayerFault(
                f"It is behind: its newest hour ended "
                f"{_fmt_local(state.newest_hour_end)}, "
                f"{hours(now - state.newest_hour_end)} ago "
                f"(normally under 1.5h).{ran}",
                LAYER_BEHIND_MEANWHILE,
            )
        )

    if state.rebuilt_at is None:
        faults.append(
            LayerFault(
                "The nightly rebuild has never completed.",
                LAYER_REBUILD_MEANWHILE,
            )
        )
    elif now - state.rebuilt_at > LAYER_REBUILD_MAX_AGE:
        faults.append(
            LayerFault(
                f"The nightly rebuild last completed "
                f"{_fmt_local(state.rebuilt_at)}, "
                f"{hours(now - state.rebuilt_at)} ago. It runs every night, "
                f"and a rebuild that fails its own checks writes nothing.",
                LAYER_REBUILD_MEANWHILE,
            )
        )

    missing = [m for m in LAYER_CURRENT_METRICS if m not in state.current_metrics]
    if missing:
        faults.append(
            LayerFault(
                f"Current conditions have no row for: {', '.join(missing)}.",
                LAYER_CURRENT_MEANWHILE,
            )
        )

    return faults


def check_layer(now: datetime | None = None) -> list[LayerFault]:
    """The layer's faults right now. Never raises: the sensor report goes
    out whatever state the layer is in, and a layer that cannot be read at
    all is itself the fault to report."""
    try:
        return layer_faults(read_layer_state(), now or datetime.now(timezone.utc))
    except Exception as exc:  # noqa: BLE001 - any failure to read is the finding
        return [
            LayerFault(
                f"It could not be read ({type(exc).__name__}: {str(exc)[:200]}).",
                "The read tools read the same tables: if the cause is there, "
                "their answers for the outdoor weather fail too.",
            )
        ]


# ─── The morning's looks for fog ────────────────────────────────────────
#
# A separate job looks for fog at the house every morning and posts an entry
# for each look to fcst.fog_look_inbox. Two of the looks are due before
# sunrise every day, each at a set height of the sun, and each posts an entry
# of some status even when it was skipped or failed. So a morning with no
# entry at all from one of them was not reported on: a fault on the job's
# side, which would otherwise read like a morning with nothing to see.

FOG_PLACE = "home"
FOG_LOOK_KIND = "predawn"
FOG_DAILY_LOOKS = (-16.0, -10.0)  # the sun's height, in degrees, in order of time

# When both looks' entries are in, by the local clock, whatever the season.
# The later look falls latest just before the clocks go back in November, at
# about 6:50 AM. A report made earlier than this judges the day before.
FOG_LOOKS_IN_BY = time(7, 30)


@dataclass
class FogLook:
    """What was heard of one daily look, as of one morning."""

    heard: bool  # an entry of any status came for the morning
    last_heard: date | None  # the latest earlier morning with an entry
    usual_time: time | None  # local time of the look when it was last taken


def read_fog_looks(morning: date) -> list[FogLook]:
    """What came of each daily look for `morning`, in order. Reads only."""
    tz = ZoneInfo(LOCAL_TZ)
    looks: list[FogLook] = []
    with connect() as conn:
        cur = conn.cursor()
        for height in FOG_DAILY_LOOKS:
            # An entry holds the height it was due at and when it began. A
            # skipped one holds its quarter-hour slot instead, which can be
            # early, so the usual time is that of the last look really taken.
            cur.execute(
                """
                SELECT local_date,
                       min(start_utc::timestamptz),
                       min(start_utc::timestamptz)
                         FILTER (WHERE look->>'status' <> 'skipped')
                  FROM fcst.fog_look_inbox
                 WHERE place_id = %s
                   AND local_date <= %s
                   AND look->>'kind' = %s
                   AND (look->>'look')::float8 = %s
                 GROUP BY local_date
                 ORDER BY local_date DESC
                 LIMIT 15
                """,
                (FOG_PLACE, morning, FOG_LOOK_KIND, height),
            )
            rows = cur.fetchall()
            earlier = [row for row in rows if row[0] < morning]
            taken = [row[2] for row in earlier if row[2] is not None]
            usual = taken[0] if taken else earlier[0][1] if earlier else None
            looks.append(
                FogLook(
                    heard=any(row[0] == morning for row in rows),
                    last_heard=earlier[0][0] if earlier else None,
                    usual_time=usual.astimezone(tz).time() if usual else None,
                )
            )
    return looks


def fog_morning(now: datetime) -> date:
    """The latest morning whose looks are in."""
    local = now.astimezone(ZoneInfo(LOCAL_TZ))
    if local.time() >= FOG_LOOKS_IN_BY:
        return local.date()
    return local.date() - timedelta(days=1)


def fog_look_faults(looks: list[FogLook], morning: date, today: date) -> list[str]:
    """One sentence for each daily look from which nothing came. A look that
    was never heard of is not in use, and is no fault."""
    whose = "this morning's" if morning == today else "yesterday morning's"
    faults: list[str] = []
    for look in looks:
        if look.heard or look.last_heard is None:
            continue
        # To the nearest five minutes: the look moves with the sun.
        minutes = 5 * round((look.usual_time.hour * 60 + look.usual_time.minute) / 5)
        about = datetime.combine(morning, time(0)) + timedelta(minutes=minutes)
        faults.append(
            f"Nothing came from {whose} look for fog at about "
            f"{about.strftime('%-I:%M %p')}. It was last heard of on "
            f"{look.last_heard.strftime('%a %b %-d')}."
        )
    return faults


def check_fog_looks(now: datetime | None = None) -> list[str]:
    """The fog looks' faults right now. Never raises, for the same reason as
    check_layer."""
    now = now or datetime.now(timezone.utc)
    morning = fog_morning(now)
    try:
        today = now.astimezone(ZoneInfo(LOCAL_TZ)).date()
        return fog_look_faults(read_fog_looks(morning), morning, today)
    except Exception as exc:  # noqa: BLE001 - any failure to read is the finding
        return [
            f"The record of the looks could not be read "
            f"({type(exc).__name__}: {str(exc)[:200]})."
        ]


@dataclass
class GapGroup:
    """One outage window affecting one or more sensors at a location.

    Sensors on the same station array drop together (same RF link), so a
    whole-array outage produces many identical Gap rows. We collapse them
    into one line ("Outdoor array — 11 sensors") to keep the report
    readable.
    """

    physical_location: str
    start_local: datetime
    end_local: datetime
    minutes: float
    readings_lost: int
    ongoing: bool
    sensor_count: int
    sensor_names: list[str]


def group_gaps(gaps: list[Gap]) -> list[GapGroup]:
    from collections import defaultdict

    buckets: dict[tuple, list[Gap]] = defaultdict(list)
    for g in gaps:
        buckets[(g.physical_location, g.start_local, g.end_local, g.ongoing)].append(g)
    groups = [
        GapGroup(
            physical_location=loc,
            start_local=start,
            end_local=end,
            ongoing=ongoing,
            minutes=gs[0].minutes,
            readings_lost=gs[0].readings_lost,
            sensor_count=len(gs),
            sensor_names=sorted(g.display_name for g in gs),
        )
        for (loc, start, end, ongoing), gs in buckets.items()
    ]
    return sorted(groups, key=lambda x: -x.minutes)


def build_report(
    gaps: list[Gap],
    coverage: list[SensorCoverage],
    hours_back: int,
    layer: list[LayerFault] | None = None,
    fog: list[str] | None = None,
) -> tuple[str, str, str]:
    """Return (subject, text_body, html_body).

    `layer` is what is wrong with the best-estimate layer (layer_faults),
    and `fog` what is wrong with the morning's looks for fog
    (fog_look_faults). With both empty or None, the report is exactly the
    sensor report: it says nothing about either on a healthy day.
    """
    layer = layer or []
    fog = fog or []
    groups = group_gaps(gaps)
    n_gaps = len(groups)  # count distinct outage windows, not per-sensor rows
    total_lost = sum(g.readings_lost * g.sensor_count for g in groups)
    ongoing = [g for g in groups if g.ongoing]

    if n_gaps == 0:
        subject = "weatherbot: all sensors healthy ✓"
    elif ongoing:
        subject = f"weatherbot: {len(ongoing)} sensor(s) OFFLINE now, {n_gaps} gap(s) in {hours_back}h"
    else:
        subject = f"weatherbot: {n_gaps} sensor gap(s) in last {hours_back}h"
    if layer or fog:
        # These lead: with the layer stale or a look missing, "all sensors
        # healthy ✓" alone would read as an all-clear.
        leads = []
        if layer:
            leads.append("best-estimate record needs attention")
        if fog:
            leads.append("morning fog looks need attention")
        sensors = "all sensors healthy" if n_gaps == 0 else subject[len("weatherbot: "):]
        subject = f"weatherbot: {'; '.join([*leads, sensors])}"

    # What the read tools do meanwhile, once per kind of fault.
    meanwhile = list(dict.fromkeys(f.meanwhile for f in layer if f.meanwhile))

    def fmt(dt: datetime) -> str:
        return dt.strftime("%a %b %-d, %-I:%M %p")

    def who(g: GapGroup) -> str:
        # "Outdoor array (11 sensors)" when a whole array drops; the single
        # sensor name when it's just one.
        if g.sensor_count == 1:
            return g.sensor_names[0]
        return f"{g.physical_location} array ({g.sensor_count} sensors)"

    # ---- text ----
    lines = [f"Weatherbot sensor-outage report — last {hours_back} hours", ""]
    if layer:
        lines.append("⚠ BEST-ESTIMATE RECORD (what the assistant and the displays answer from):")
        lines += [f"  • {f.text}" for f in layer]
        lines += [f"  Meanwhile: {m}" for m in meanwhile]
        lines.append("")
    if fog:
        lines.append("⚠ MORNING LOOKS FOR FOG:")
        lines += [f"  • {f}" for f in fog]
        lines.append("")
    if not groups:
        lines.append("No gaps over 15 minutes on any active reliable sensor. ✓")
    else:
        lines.append(f"{n_gaps} outage window(s), ~{total_lost} readings lost.")
        if ongoing:
            lines.append("")
            lines.append("⚠ CURRENTLY OFFLINE (no recent reading):")
            for g in ongoing:
                lines.append(
                    f"  • {who(g)}: last seen {fmt(g.start_local)} "
                    f"({g.minutes/60:.1f}h ago)"
                )
        past = [g for g in groups if not g.ongoing]
        if past:
            lines.append("")
            lines.append("Outage windows (resolved):")
            for g in past:
                lines.append(
                    f"  • {who(g)}: {fmt(g.start_local)} → {fmt(g.end_local)} "
                    f"({g.minutes/60:.1f}h, ~{g.readings_lost} lost per sensor)"
                )
    lines += ["", "Coverage (readings vs expected in window):"]
    for c in coverage:
        flag = " ⚠" if c.pct_of_expected < 90 else ""
        lines.append(
            f"  {c.display_name:32s} {c.pct_of_expected:5.1f}%  "
            f"(behind {c.minutes_behind:.0f} min){flag}"
        )
    text_body = "\n".join(lines)

    # ---- html ----
    def esc(s: str) -> str:
        return s.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")

    html = [f"<h2>Weatherbot outage report — last {hours_back}h</h2>"]
    if layer:
        html.append(
            "<p style='color:#b00'><b>⚠ Best-estimate record</b> "
            "(what the assistant and the displays answer from):</p><ul>"
        )
        html += [f"<li>{esc(f.text)}</li>" for f in layer]
        html.append("</ul>")
        html += [f"<p>Meanwhile: {esc(m)}</p>" for m in meanwhile]
    if fog:
        html.append("<p style='color:#b00'><b>⚠ Morning looks for fog:</b></p><ul>")
        html += [f"<li>{esc(f)}</li>" for f in fog]
        html.append("</ul>")
    if not groups:
        html.append("<p>✅ No gaps over 15 minutes on any active reliable sensor.</p>")
    else:
        html.append(
            f"<p><b>{n_gaps} outage window(s)</b>, ~{total_lost} readings lost.</p>"
        )
        if ongoing:
            html.append("<p style='color:#b00'><b>⚠ Currently offline:</b></p><ul>")
            for g in ongoing:
                html.append(
                    f"<li>{esc(who(g))} — last seen {fmt(g.start_local)} "
                    f"({g.minutes/60:.1f}h ago)</li>"
                )
            html.append("</ul>")
        past = [g for g in groups if not g.ongoing]
        if past:
            html.append("<p><b>Outage windows (resolved):</b></p><ul>")
            for g in past:
                html.append(
                    f"<li>{esc(who(g))}: {fmt(g.start_local)} → "
                    f"{fmt(g.end_local)} ({g.minutes/60:.1f}h, ~{g.readings_lost} lost/sensor)</li>"
                )
            html.append("</ul>")
    html.append("<p><b>Coverage:</b></p><table cellpadding=4>")
    for c in coverage:
        color = "#b00" if c.pct_of_expected < 90 else "#060"
        html.append(
            f"<tr><td>{esc(c.display_name)}</td>"
            f"<td style='color:{color};text-align:right'>{c.pct_of_expected:.1f}%</td>"
            f"<td style='text-align:right'>behind {c.minutes_behind:.0f} min</td></tr>"
        )
    html.append("</table>")
    html_body = "\n".join(html)

    return subject, text_body, html_body


def send_email(subject: str, text_body: str, html_body: str) -> None:
    """Send the report via the Gmail API using an OAuth2 refresh token.

    Requires secrets GMAIL_CLIENT_ID / GMAIL_CLIENT_SECRET /
    GMAIL_REFRESH_TOKEN and env vars REPORT_FROM_EMAIL / REPORT_TO_EMAIL.
    Imports are local so the report generator (and its tests) don't need
    the Gmail libraries unless actually sending.
    """
    from google.oauth2.credentials import Credentials
    from googleapiclient.discovery import build

    client_id = secrets.access(os.environ["SECRET_GMAIL_CLIENT_ID"])
    client_secret = secrets.access(os.environ["SECRET_GMAIL_CLIENT_SECRET"])
    refresh_token = secrets.access(os.environ["SECRET_GMAIL_REFRESH_TOKEN"])
    from_addr = os.environ["REPORT_FROM_EMAIL"]
    to_addr = os.environ["REPORT_TO_EMAIL"]

    creds = Credentials(
        token=None,
        refresh_token=refresh_token,
        client_id=client_id,
        client_secret=client_secret,
        token_uri="https://oauth2.googleapis.com/token",
        scopes=["https://www.googleapis.com/auth/gmail.send"],
    )
    service = build("gmail", "v1", credentials=creds, cache_discovery=False)

    msg = MIMEMultipart("alternative")
    msg["To"] = to_addr
    msg["From"] = from_addr
    msg["Subject"] = subject
    msg.attach(MIMEText(text_body, "plain"))
    msg.attach(MIMEText(html_body, "html"))
    raw = base64.urlsafe_b64encode(msg.as_bytes()).decode()
    service.users().messages().send(userId="me", body={"raw": raw}).execute()


def run(hours_back: int = 24, send: bool = False) -> str:
    """Generate the report; email it when send=True, else return the text."""
    gaps, coverage = find_gaps(hours_back)
    subject, text_body, html_body = build_report(
        gaps, coverage, hours_back, layer=check_layer(), fog=check_fog_looks()
    )
    if send:
        send_email(subject, text_body, html_body)
    return f"{subject}\n\n{text_body}"
