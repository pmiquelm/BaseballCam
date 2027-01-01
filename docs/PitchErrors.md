# Why V5 misses pitches and calls false ones

A record of the investigation of 2027-01-01. Nothing in the detector was changed. V5 as on main, ten marked clips, 213 pitches, three readings
of each clip that start a frame apart: 192.3 found and 10 false on average (577 of 639, 30 false over the three).

"Runs" below says in how many of the three readings it goes wrong. Each error was replayed with one thing changed at a time.

## Missed pitches: 27 (14 in every run, 7 in two, 6 in one)

| Cause | Pitches (runs) | What puts it right |
|---|---|---|
| The clip has just started | Tke 7.9 (3), SDBM 4.0 (3), SDBM 16.6 (3), h3fV 8.4 (3), zRQc 9.2 (3), edR 24.5 (3) | the right place from the first second: edR, SDBM 16.6; and no 10 s of listening: Tke, zRQc, h3fV (2 of 3). SDBM 4.0: nothing tried |
| Watching the wrong person | h3fV 54.0 (3), keR0 164.4 (2), zRQc 52.6 (1) | the right place |
| Pitcher hidden in the throw | SDBM 545.9, 565.1, 593.4 (3 each), zRQc 539.2 (3) | a usual throw signal and video value together |
| The video model says no | QmSA 578.7 (3), 4uVR 228.2 (3), SDBM 258.5 (3), 4uVR 268.5 (2), QmSA 290.1 (2), QmSA 155.0 (1), SDBM 234.0 (1) | its usual value |
| Throwing motion weak | edR 121.1 (2), edR 582.2 (2), QmSA 592.8 (1) | a usual throw signal |
| Called at the wrong moment | SDBM 502.5 (2), SDBM 478.4 (1), edR 560.1 (1) | the throw signal at the right time |
| Mixed | zRQc 152.4 (2) | one run: no false call just before; other run: the video model |

## False calls: 22 (2 in every run, 4 in two, 16 in one)

| Cause | Calls (runs) |
|---|---|
| Pickoff or stopped play | QmSA 198.9 (1), QmSA 467.6 (1), 4uVR 322.5 (1), zRQc 111.9 (1), zRQc 73.2 (2) |
| A real pitch at the wrong moment | SDBM 502.9 (2), SDBM 478.9 (1), edR 560.9 (1), zRQc 151.3 (1) |
| Somebody moves in front of the pitcher | 4uVR 73.7 (1), 4uVR 151.4 (1), zRQc 86.0 (2), zRQc 508.0 (1) |
| The pitcher bends to the mound | elON 145.8 (3), 214.3 (1), 283.6 (1) |
| Warm-up throw over 2 s after its mark | elON 582.3 (3), 4uVR 32.0 (2), SDBM 370.5 (1) |
| Watching the wrong person | keR0 75.3 (1), keR0 95.8 (1), SDBM 415.0 (1) |

## What the video model can do to a score

It adds at most about +0.8 and takes away up to about 6.6. A pitch with the usual other signals is lost once it goes under about -2.9,
with the strongest possible ones under about -4.4. Limiting how far it can pull down, for understanding only:

| Lowest value allowed | Found | False |
|---|---|---|
| -8 (V5) | 192.3 | 10.0 |
| -4 | 191.3 | 13.0 |
| -3 | 193.0 | 16.7 |
| -2 | 192.7 | 23.7 |
| -1 | 192.0 | 44.3 |

## Missed against found (after 25 s, right place: 606 readings of 203 pitches, 38 misses)

| Property | Missed with it | Missed without | Within clips: seen / expected |
|---|---|---|---|
| In the first 25 s (all pitches) | 18 of 27 | 44 of 612 | 18 / 4.2 |
| Wrong or no place (after 25 s) | 6 of 6 | 38 of 606 | 6 / 0.3 |
| Body seen under 85% of the clip's usual | 14 of 60 | 24 of 510 | 14 / 6.0 |
| No throw signal | 18 of 22 | 20 of 584 | 18 / 4.3 |
| Video model under -2 | 17 of 24 | 13 of 574 | 17 / 2.7 |
| Quick delivery (1.5 s or less) | 17 of 186 | 21 of 420 | 17 / 14.3 |
| Last 2 minutes | 21 of 120 | 17 of 486 | 21 / 9.1 |
| Night clip (SDBM, 4uVR) | 21 of 111 | 17 of 495 | can't be told from the clip |
| Pitcher under 60 px | 5 of 120 | 33 of 486 | can't be told from the clip |
| Under 15 s since the last pitch | 4 of 177 | 34 of 429 | 4 / 6.6 |
| No ball signal | 25 of 296 | 13 of 310 | 25 / 24.6 |
| No sound signal | 18 of 126 | 20 of 480 | 18 / 19.1 |

"Expected" is what the clip's own miss rate would give. The last 2 minutes stand out because of SDBM's hidden pitcher.

Numbers, pictures, scripts and the lab-only switches are on the iMac in `~/DirectorLab/bench/errors`.
