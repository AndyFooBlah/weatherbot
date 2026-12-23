"""What build_report returned for the two fixtures of test_outage_report.py
BEFORE the report knew about the best-estimate layer (captured from that
code, not written by hand). A healthy layer must leave the report exactly
like this; do not edit these to make a test pass."""

HEALTHY_SUBJECT = 'weatherbot: all sensors healthy ✓'
HEALTHY_TEXT = 'Weatherbot sensor-outage report — last 24 hours\n\nNo gaps over 15 minutes on any active reliable sensor. ✓\n\nCoverage (readings vs expected in window):\n  Garage temperature               100.0%  (behind 3 min)'
HEALTHY_HTML = "<h2>Weatherbot outage report — last 24h</h2>\n<p>✅ No gaps over 15 minutes on any active reliable sensor.</p>\n<p><b>Coverage:</b></p><table cellpadding=4>\n<tr><td>Garage temperature</td><td style='color:#060;text-align:right'>100.0%</td><td style='text-align:right'>behind 3 min</td></tr>\n</table>"
GAPS_SUBJECT = 'weatherbot: 1 sensor(s) OFFLINE now, 2 gap(s) in 24h'
GAPS_TEXT = 'Weatherbot sensor-outage report — last 24 hours\n\n2 outage window(s), ~111 readings lost.\n\n⚠ CURRENTLY OFFLINE (no recent reading):\n  • Pool temperature: last seen Tue Mar 10, 4:50 AM (3.2h ago)\n\nOutage windows (resolved):\n  • Outdoor array (2 sensors): Mon Mar 9, 10:05 PM → Tue Mar 10, 1:15 AM (3.2h, ~37 lost per sensor)\n\nCoverage (readings vs expected in window):\n  Garage temperature               100.0%  (behind 3 min)\n  Outdoor temperature               86.8%  (behind 190 min) ⚠'
GAPS_HTML = "<h2>Weatherbot outage report — last 24h</h2>\n<p><b>2 outage window(s)</b>, ~111 readings lost.</p>\n<p style='color:#b00'><b>⚠ Currently offline:</b></p><ul>\n<li>Pool temperature — last seen Tue Mar 10, 4:50 AM (3.2h ago)</li>\n</ul>\n<p><b>Outage windows (resolved):</b></p><ul>\n<li>Outdoor array (2 sensors): Mon Mar 9, 10:05 PM → Tue Mar 10, 1:15 AM (3.2h, ~37 lost/sensor)</li>\n</ul>\n<p><b>Coverage:</b></p><table cellpadding=4>\n<tr><td>Garage temperature</td><td style='color:#060;text-align:right'>100.0%</td><td style='text-align:right'>behind 3 min</td></tr>\n<tr><td>Outdoor temperature</td><td style='color:#b00;text-align:right'>86.8%</td><td style='text-align:right'>behind 190 min</td></tr>\n</table>"
