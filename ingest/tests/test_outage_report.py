"""The daily outage report: the best-estimate layer's faults, the morning's
looks for fog, and that a healthy day's report is unchanged. Made-up sensors and dates; no database.

Run from ingest/:  uv run python -m unittest discover -s tests -v
"""

from __future__ import annotations

import unittest
from datetime import date, datetime, time, timedelta
from unittest import mock
from zoneinfo import ZoneInfo

import weatherbot_ingest.outage_report as r

import golden_report as golden

TZ = ZoneInfo(r.LOCAL_TZ)


def at(day: int, hour: int, minute: int = 0, second: int = 0) -> datetime:
    """A local time in March 2026 (made up)."""
    return datetime(2026, 3, day, hour, minute, second, tzinfo=TZ)


COVERAGE = [
    r.SensorCoverage("Garage temperature", "Garage", 288, 100.0, 3.0),
    r.SensorCoverage("Outdoor temperature", "Outdoor", 250, 86.8, 190.0),
]
GAPS = [
    r.Gap("a", "Outdoor temperature", "Outdoor", at(9, 22, 5), at(10, 1, 15), 190.0, 37, False),
    r.Gap("b", "Outdoor humidity", "Outdoor", at(9, 22, 5), at(10, 1, 15), 190.0, 37, False),
    r.Gap("", "Pool temperature", "Pool", at(10, 4, 50), at(10, 8, 0), 190.0, 37, True),
]

# The report runs at 8:00 AM local; the job needs a few seconds to start.
REPORT_TIME = at(10, 8, 0, 5)


def state(
    newest_hour_end: datetime | None = at(10, 7),
    hourly_computed_at: datetime | None = at(10, 7, 22),
    rebuilt_at: datetime | None = at(10, 1, 48),
    current_metrics: list[str] | None = None,
) -> r.LayerState:
    """A healthy layer as the 8 AM report finds it, unless told otherwise."""
    return r.LayerState(
        newest_hour_end=newest_hour_end,
        hourly_computed_at=hourly_computed_at,
        rebuilt_at=rebuilt_at,
        current_metrics=list(r.LAYER_CURRENT_METRICS) if current_metrics is None else current_metrics,
    )


class LayerFaults(unittest.TestCase):
    def test_a_healthy_layer_has_no_faults(self):
        self.assertEqual(r.layer_faults(state(), REPORT_TIME), [])

    def test_healthy_at_any_minute_of_the_hour(self):
        # Just before the run at 25 past, the newest hour ended 1 h 24 min ago.
        self.assertEqual(r.layer_faults(state(), at(10, 8, 24)), [])
        # Just after it, the layer reaches the top of the hour.
        fresh = state(newest_hour_end=at(10, 8), hourly_computed_at=at(10, 8, 22))
        self.assertEqual(r.layer_faults(fresh, at(10, 8, 26)), [])

    def test_one_missed_hourly_run_is_not_reported_at_report_time(self):
        one_missed = state(newest_hour_end=at(10, 6), hourly_computed_at=at(10, 6, 22))
        self.assertEqual(r.layer_faults(one_missed, REPORT_TIME), [])

    def test_two_missed_hourly_runs_are_reported(self):
        two_missed = state(newest_hour_end=at(10, 5), hourly_computed_at=at(10, 5, 22))
        faults = r.layer_faults(two_missed, REPORT_TIME)
        self.assertEqual(len(faults), 1)
        self.assertEqual(
            faults[0].text,
            "It is behind: its newest hour ended Tue Mar 10, 5:00 AM, 3.0h ago "
            "(normally under 1.5h). The hourly run last wrote Tue Mar 10, 5:22 AM.",
        )
        self.assertEqual(faults[0].meanwhile, r.LAYER_BEHIND_MEANWHILE)

    def test_a_layer_stopped_since_last_evening(self):
        stopped = state(newest_hour_end=at(9, 23), hourly_computed_at=at(9, 23, 22))
        (fault,) = r.layer_faults(stopped, REPORT_TIME)
        self.assertIn("ended Mon Mar 9, 11:00 PM, 9.0h ago", fault.text)

    def test_the_lag_limit_itself(self):
        edge = state(newest_hour_end=REPORT_TIME - r.LAYER_MAX_LAG)
        self.assertEqual(r.layer_faults(edge, REPORT_TIME), [])
        past = state(newest_hour_end=REPORT_TIME - r.LAYER_MAX_LAG - timedelta(seconds=1))
        self.assertEqual(len(r.layer_faults(past, REPORT_TIME)), 1)

    def test_an_empty_layer(self):
        empty = state(newest_hour_end=None, hourly_computed_at=None)
        (fault,) = r.layer_faults(empty, REPORT_TIME)
        self.assertEqual(fault.text, "It holds no hours at all.")

    def test_rebuild_healthy_through_the_day(self):
        # Just before tonight's rebuild, last night's is under 24 hours old.
        self.assertEqual(r.layer_faults(state(newest_hour_end=at(11, 0)), at(11, 1, 30)), [])
        # A rebuild an hour late is still inside the limit.
        self.assertEqual(r.layer_faults(state(newest_hour_end=at(11, 1)), at(11, 2, 45)), [])

    def test_a_missed_nightly_rebuild_is_reported(self):
        missed = state(rebuilt_at=at(9, 1, 48))
        (fault,) = r.layer_faults(missed, REPORT_TIME)
        self.assertEqual(
            fault.text,
            "The nightly rebuild last completed Mon Mar 9, 1:48 AM, 30.2h ago. "
            "It runs every night, and a rebuild that fails its own checks writes nothing.",
        )
        self.assertEqual(fault.meanwhile, r.LAYER_REBUILD_MEANWHILE)

    def test_a_rebuild_that_never_completed(self):
        (fault,) = r.layer_faults(state(rebuilt_at=None), REPORT_TIME)
        self.assertEqual(fault.text, "The nightly rebuild has never completed.")

    def test_current_conditions_short_of_rows(self):
        short = state(current_metrics=[m for m in r.LAYER_CURRENT_METRICS if m not in ("pressure", "wind_speed")])
        (fault,) = r.layer_faults(short, REPORT_TIME)
        self.assertEqual(fault.text, "Current conditions have no row for: pressure, wind_speed.")
        self.assertEqual(fault.meanwhile, r.LAYER_CURRENT_MEANWHILE)

    def test_more_current_rows_than_expected_is_fine(self):
        more = state(current_metrics=[*r.LAYER_CURRENT_METRICS, "solar_radiation", "uv_index"])
        self.assertEqual(r.layer_faults(more, REPORT_TIME), [])

    def test_every_fault_at_once(self):
        bad = state(
            newest_hour_end=at(8, 23), hourly_computed_at=at(8, 23, 22),
            rebuilt_at=at(8, 1, 48), current_metrics=[],
        )
        self.assertEqual(len(r.layer_faults(bad, REPORT_TIME)), 3)

    def test_times_are_local_whatever_zone_they_arrive_in(self):
        utc = ZoneInfo("UTC")
        two_missed = state(
            newest_hour_end=at(10, 5).astimezone(utc),
            hourly_computed_at=at(10, 5, 22).astimezone(utc),
        )
        (fault,) = r.layer_faults(two_missed, REPORT_TIME.astimezone(utc))
        self.assertIn("ended Tue Mar 10, 5:00 AM", fault.text)
        self.assertIn("last wrote Tue Mar 10, 5:22 AM", fault.text)


class CheckLayer(unittest.TestCase):
    def test_a_layer_that_cannot_be_read_is_a_fault_not_a_crash(self):
        with mock.patch.object(r, "read_layer_state", side_effect=RuntimeError("relation best.status does not exist")):
            (fault,) = r.check_layer(REPORT_TIME)
        self.assertEqual(
            fault.text,
            "It could not be read (RuntimeError: relation best.status does not exist).",
        )

    def test_reads_then_judges(self):
        with mock.patch.object(r, "read_layer_state", return_value=state()):
            self.assertEqual(r.check_layer(REPORT_TIME), [])


TODAY = date(2026, 3, 10)
YESTERDAY = date(2026, 3, 9)


def look(heard: bool = True, last_heard: date | None = YESTERDAY, usual_time: time | None = time(6, 31, 40)) -> r.FogLook:
    return r.FogLook(heard, last_heard, usual_time if last_heard else None)


class FogLooks(unittest.TestCase):
    def test_a_morning_with_both_looks_has_no_faults(self):
        self.assertEqual(r.fog_look_faults([look(), look()], TODAY, TODAY), [])

    def test_a_missing_look_is_named_by_its_time(self):
        first = look(heard=False, usual_time=time(6, 1, 50))
        self.assertEqual(
            r.fog_look_faults([first, look()], TODAY, TODAY),
            ["Nothing came from this morning's look for fog at about 6:00 AM. It was last heard of on Mon Mar 9."],
        )

    def test_both_missing_are_two_faults_in_order(self):
        faults = r.fog_look_faults(
            [look(heard=False, usual_time=time(6, 0)), look(heard=False)], TODAY, TODAY)
        self.assertEqual(len(faults), 2)
        self.assertIn("6:00 AM", faults[0])
        self.assertIn("6:30 AM", faults[1])

    def test_a_look_never_heard_of_is_not_in_use(self):
        self.assertEqual(r.fog_look_faults([look(heard=False, last_heard=None)], TODAY, TODAY), [])

    def test_a_look_silent_for_days_says_since_when(self):
        (fault,) = r.fog_look_faults([look(heard=False, last_heard=date(2026, 3, 6))], TODAY, TODAY)
        self.assertTrue(fault.endswith("It was last heard of on Fri Mar 6."))

    def test_the_time_rounds_over_the_hour(self):
        (fault,) = r.fog_look_faults([look(heard=False, usual_time=time(5, 58))], TODAY, TODAY)
        self.assertIn("about 6:00 AM", fault)

    def test_a_report_before_the_looks_are_in_judges_the_day_before(self):
        self.assertEqual(r.fog_morning(REPORT_TIME), TODAY)
        self.assertEqual(r.fog_morning(at(10, 7, 30)), TODAY)
        self.assertEqual(r.fog_morning(at(10, 7, 29)), YESTERDAY)
        (fault,) = r.fog_look_faults([look(heard=False)], YESTERDAY, TODAY)
        self.assertIn("yesterday morning's look", fault)

    def test_reads_the_morning_then_judges(self):
        with mock.patch.object(r, "read_fog_looks", return_value=[look(), look(heard=False)]) as read:
            self.assertEqual(len(r.check_fog_looks(REPORT_TIME)), 1)
        read.assert_called_once_with(TODAY)

    def test_looks_that_cannot_be_read_are_a_fault_not_a_crash(self):
        with mock.patch.object(r, "read_fog_looks", side_effect=RuntimeError("no such table")):
            self.assertEqual(
                r.check_fog_looks(REPORT_TIME),
                ["The record of the looks could not be read (RuntimeError: no such table)."],
            )


class ReportText(unittest.TestCase):
    def test_a_healthy_day_reads_exactly_as_before(self):
        for nothing in (None, []):
            self.assertEqual(
                r.build_report([], COVERAGE[:1], 24, layer=nothing, fog=nothing),
                (golden.HEALTHY_SUBJECT, golden.HEALTHY_TEXT, golden.HEALTHY_HTML),
            )
        self.assertEqual(
            r.build_report([], COVERAGE[:1], 24),
            (golden.HEALTHY_SUBJECT, golden.HEALTHY_TEXT, golden.HEALTHY_HTML),
        )

    def test_sensor_gaps_read_exactly_as_before_when_the_layer_is_healthy(self):
        self.assertEqual(
            r.build_report(GAPS, COVERAGE, 24, layer=[], fog=[]),
            (golden.GAPS_SUBJECT, golden.GAPS_TEXT, golden.GAPS_HTML),
        )

    def test_a_healthy_report_does_not_mention_the_layer(self):
        for part in r.build_report(GAPS, COVERAGE, 24, layer=[]):
            self.assertNotIn("best-estimate", part.lower())

    def test_a_healthy_report_does_not_mention_fog(self):
        for part in r.build_report(GAPS, COVERAGE, 24, fog=[]):
            self.assertNotIn("fog", part.lower())

    def test_a_missing_fog_look_leads_the_report(self):
        faults = r.fog_look_faults([look(heard=False)], TODAY, TODAY)
        subject, text, html = r.build_report([], COVERAGE[:1], 24, fog=faults)
        self.assertEqual(subject, "weatherbot: morning fog looks need attention; all sensors healthy")
        head, _, rest = golden.HEALTHY_TEXT.partition("\n\n")
        self.assertEqual(text, f"{head}\n\n⚠ MORNING LOOKS FOR FOG:\n  • {faults[0]}\n\n{rest}")
        h_head, _, h_rest = golden.HEALTHY_HTML.partition("\n")
        self.assertEqual(
            html,
            f"{h_head}\n<p style='color:#b00'><b>⚠ Morning looks for fog:</b></p><ul>\n"
            f"<li>{faults[0]}</li>\n</ul>\n{h_rest}",
        )

    def test_a_stale_layer_and_a_missing_look_both_lead(self):
        layer = r.layer_faults(state(rebuilt_at=at(9, 1, 48)), REPORT_TIME)
        fog = r.fog_look_faults([look(heard=False)], TODAY, TODAY)
        subject, text, _ = r.build_report(GAPS, COVERAGE, 24, layer=layer, fog=fog)
        self.assertEqual(
            subject,
            "weatherbot: best-estimate record needs attention; morning fog looks need attention; "
            "1 sensor(s) OFFLINE now, 2 gap(s) in 24h",
        )
        self.assertLess(text.index("BEST-ESTIMATE RECORD"), text.index("MORNING LOOKS FOR FOG"))
        self.assertTrue(text.endswith(golden.GAPS_TEXT.partition("\n\n")[2]))

    def test_a_stale_layer_leads_the_report(self):
        stopped = state(newest_hour_end=at(9, 23), hourly_computed_at=at(9, 23, 22))
        faults = r.layer_faults(stopped, REPORT_TIME)
        subject, text, html = r.build_report([], COVERAGE[:1], 24, layer=faults)
        self.assertEqual(subject, "weatherbot: best-estimate record needs attention; all sensors healthy")
        self.assertNotIn("✓", subject)
        head, _, rest = golden.HEALTHY_TEXT.partition("\n\n")
        self.assertEqual(
            text,
            head + "\n\n"
            "⚠ BEST-ESTIMATE RECORD (what the assistant and the displays answer from):\n"
            "  • It is behind: its newest hour ended Mon Mar 9, 11:00 PM, 9.0h ago "
            "(normally under 1.5h). The hourly run last wrote Mon Mar 9, 11:22 PM.\n"
            f"  Meanwhile: {r.LAYER_BEHIND_MEANWHILE}\n\n" + rest,
        )
        # The sensor part of the HTML is untouched; the section sits under the heading.
        h_head, _, h_rest = golden.HEALTHY_HTML.partition("\n")
        self.assertTrue(html.startswith(h_head + "\n<p style='color:#b00'><b>⚠ Best-estimate record</b>"))
        self.assertTrue(html.endswith(h_rest))
        self.assertIn("<li>It is behind: its newest hour ended Mon Mar 9, 11:00 PM", html)
        self.assertIn(f"<p>Meanwhile: {r.LAYER_BEHIND_MEANWHILE}</p>", html)

    def test_a_stale_layer_with_sensor_gaps_keeps_the_sensor_headline(self):
        faults = r.layer_faults(state(rebuilt_at=at(9, 1, 48)), REPORT_TIME)
        subject, text, _ = r.build_report(GAPS, COVERAGE, 24, layer=faults)
        self.assertEqual(
            subject,
            "weatherbot: best-estimate record needs attention; 1 sensor(s) OFFLINE now, 2 gap(s) in 24h",
        )
        self.assertTrue(text.endswith(golden.GAPS_TEXT.partition("\n\n")[2]))

    def test_each_meanwhile_sentence_is_printed_once(self):
        bad = state(
            newest_hour_end=None, hourly_computed_at=None,
            rebuilt_at=at(8, 1, 48), current_metrics=[],
        )
        faults = r.layer_faults(bad, REPORT_TIME)
        faults.append(r.LayerFault("A second fault of the first kind.", r.LAYER_BEHIND_MEANWHILE))
        _, text, html = r.build_report([], COVERAGE[:1], 24, layer=faults)
        self.assertEqual(text.count("Meanwhile:"), 3)
        self.assertEqual(html.count("Meanwhile:"), 3)
        self.assertEqual(text.count("  • "), 4)

    def test_html_escapes_the_fault_text(self):
        fault = r.LayerFault("It could not be read (Error: a <b> & c).", "")
        _, text, html = r.build_report([], COVERAGE[:1], 24, layer=[fault])
        self.assertIn("<li>It could not be read (Error: a &lt;b&gt; &amp; c).</li>", html)
        self.assertNotIn("Meanwhile", text)


class Run(unittest.TestCase):
    def test_run_reports_the_layer_and_sends_nothing_on_a_dry_run(self):
        stopped = state(newest_hour_end=at(9, 23), hourly_computed_at=at(9, 23, 22))
        with (
            mock.patch.object(r, "find_gaps", return_value=([], COVERAGE[:1])),
            mock.patch.object(r, "check_layer", return_value=r.layer_faults(stopped, REPORT_TIME)),
            mock.patch.object(r, "check_fog_looks", return_value=["Nothing came."]),
            mock.patch.object(r, "send_email") as send,
        ):
            out = r.run(hours_back=24, send=False)
        send.assert_not_called()
        self.assertTrue(out.startswith("weatherbot: best-estimate record needs attention; morning fog looks need attention; all sensors healthy\n\n"))
        self.assertIn("BEST-ESTIMATE RECORD", out)
        self.assertIn("  • Nothing came.", out)

    def test_run_on_a_healthy_day_is_the_sensor_report(self):
        with (
            mock.patch.object(r, "find_gaps", return_value=([], COVERAGE[:1])),
            mock.patch.object(r, "check_layer", return_value=[]),
            mock.patch.object(r, "check_fog_looks", return_value=[]),
        ):
            out = r.run(hours_back=24, send=False)
        self.assertEqual(out, f"{golden.HEALTHY_SUBJECT}\n\n{golden.HEALTHY_TEXT}")


if __name__ == "__main__":
    unittest.main()
