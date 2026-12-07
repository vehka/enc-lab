# enc-lab

A norns script for measuring rotary-encoder drift and bounce. It records two
layers side by side:

- **kernel**: every event the Linux `rotary-encoder` driver produces, with
  its kernel timestamp, read by a small Python helper (`lib/enclab_helper.py`)
  and sent to the script over OSC. This is the measurement.
- **norns**: what the script's `enc(n, d)` actually receives from matron, with
  acceleration off and sensitivity 1. The difference shows how many kernel
  steps matron drops, and the dispatch latency.

It guides you through a fixed test protocol using the keys and the screen,
saves each run as a labelled session, and compares two sessions (for example
before and after soldering capacitors) on the device or on a desktop.

Targets: fates (4 encoders) and norns shield (3 encoders), on 2.x and 3.x
images. It needs no engine and makes no sound.

## Install

From maiden's REPL:

```
;install https://github.com/vehka/enc-lab
```

or copy this directory to `~/dust/code/enc-lab/` on the device. Load
`enc-lab` from SELECT. The helper starts by itself (PARAMS > ENC-LAB >
helper = auto) and stops when you leave the script.

If the HOME page says `kernel: failed`, start the helper by hand over SSH
and set the helper param to `manual`:

```
python3 ~/dust/code/enc-lab/lib/enclab_helper.py
```

The script still works without the helper, on the norns layer alone.

## Controls

| Page | Controls |
|---|---|
| HOME | E2 select, K3 open (new run / live / sessions / compare) |
| LIVE | turn anything; K3 reset counters, K2 back to HOME |
| RUN | keys only: K3 start / done / next, K2 back / redo, **hold K2** to quit the run |
| SESSIONS | E2 scroll, K3 open summary, K2 mark A → B → none |
| SUMMARY | E2 scroll, K3 open the row: *table*, a phase, or *notes*; K2 back |
| TABLE / PHASE | E2 scroll, K2 back |
| COMPARE | E2 scroll, K2 back |

E1 switches between HOME, SESSIONS and COMPARE. In LIVE and RUN the encoders
are the thing being measured, so they never navigate there.

## Protocol

Every phase records all encoders, so steps on an untouched knob show up too.

| Phase | What you do | What it measures |
|---|---|---|
| idle | hands off for 60/120/300 s | true drift: any step fails |
| touch | rest a finger on E*n* and wiggle without turning (15 s) | drift from mechanical play |
| cw / ccw | mark E*n*, turn it exactly one full turn, slowly, then K3 | steps per turn (ccw checked against cw), wrong-direction steps |
| slow | turn about 1/4 turn as slowly and steadily as you can, then K3 | flicker while a contact sits on its edge |
| fast | spin E*n* fast both ways (10 s) | bounce: clean steps % |
| fast count | mark E*n*, spin it fast clockwise exactly *T* turns, then K3 | missed/extra steps at speed |
| tap | tap the case near the encoders (10 s) | contact chatter from vibration |

The quick protocol runs idle, cw, ccw, fast and fast count. The full protocol
runs all eight phases. *T* (fast count turns, default 2) and `bounce_ms` are
params.

**Turns, not detents.** Some encoders have detents (clicks), others are
completely smooth (the fates units this was built on). Counted phases ask
for full turns against a mark on the knob, never for a number of detents, so
the protocol works the same for both, and the screen shows no step target:
stop at the mark, not at a number. The slow cw turn measures the knob's steps
per turn (about 40 on the fates). The ccw turn is checked against cw, and the
fast count against *T* × the slow steps per turn, with a tolerance of 5% (at
least 2 steps) for overshooting the mark.

**Steps and events.** An *event* is one report from the kernel (+1 or −1).
A *step* is one real contact transition of the encoder (on a detented
encoder, one or more per detent). Every event of one step (the real step
plus any contact chatter) comes in a burst; at least 2 ms of quiet separates
two steps. A healthy encoder gives exactly one event per step. The fast
spin's headline is **clean steps %**: the share of steps that produced
exactly one event. Being a share, it doesn't depend on how fast or how long
you spun, so before and after runs compare fairly. Events per step and the
worst step show how bad the bad ones were. Below 90% clean the verdict is
BOUNCE, below 99% CHATTER.

A smooth encoder can come to rest exactly on a contact edge, so idle, touch
and tap (the full protocol) are worth running on those.

A direction change is a *reversal* (`rev`). In the fast spin your own
back-and-forth turns are reversals too, but they come hundreds of ms apart and
don't count as fast ones.

Use the fast spin for bounce and the fast count for accuracy: with
back-and-forth there is no known right answer, with the fast count there is.

**Pauses and regrips.** Nobody turns a knob a full turn in one grip. Counted
phases end on K3, not on a timer, so pauses are fine. A reversal that comes
after at least `pause_ms` (150 ms) without steps starts a *regrip* run. The
wrong-direction steps in it are reported ("back at regrips") but don't fail the
phase. Steps per turn and missed/extra steps are computed from the **net**
movement, so a backtrack that you turn forward again cancels out. A
wrong-direction step in the middle of a motion is still `WRONG DIR`.
The thresholds are in one table at the top of `lib/metrics.lua`.

## Sessions

```
~/dust/data/enc-lab/sessions/<YYMMDD-HHMMSS>_<label>/
├── events.csv    layer,phase,knob,value,t_us   (t_us from session start)
├── summary.lua   meta + metrics per phase, knob and layer
└── notes.txt     optional notes
```

Phase tags are `idle`, `tap` or `<phase>.<knob>` (`cw.2`, `fcount.2`). A run
that you quit, or that is interrupted, is saved with `status = "incomplete"`.

In SUMMARY, *table* shows the key numbers per encoder (the same metrics as
COMPARE; the bottom line explains the top row, K3 shows it in full), and each phase opens to its whole
verdict and its numbers: events, reversals, steps, gap histogram, what Lua
received and the latency.

Summaries from an older format are brought up to date when loaded: the
metrics and verdicts are recomputed from `events.csv`.

Desktop comparison:

```
scp -r we@fates.local:dust/data/enc-lab/sessions ./sessions
python3 tools/compare.py --list sessions
python3 tools/compare.py --show sessions/<id>                # one session's table
python3 tools/compare.py sessions/<before> sessions/<after> -v
```

`tools/enc_drift.py` is a standalone SSH tool that reads the same kernel
devices and prints every step. It can run alongside the script to cross-check
the kernel counts.

## Notes on the measurement

- matron's encoder thread filters events with `clock()` (process CPU time),
  so the norns layer depends on load. That is why the kernel layer exists.
- The helper reads `/dev/input/by-path/*knob*-event`, falling back to the
  `rotary-encoder` handlers in `/proc/bus/input/devices`. matron doesn't keep
  the devices grabbed, so both can read them.
- Kernel timestamps are converted to the realtime clock if the evdev clock
  turns out to be monotonic (reported as `evdev clock` on HOME).
- OSC messages use the `/enclab/` namespace. `/remote/...` and `/param/...`
  would also be handled by norns core.

## Capacitors

The fates overlay uses the Pi's internal pull-ups (about 50 kΩ). A capacitor
from each encoder signal pin to ground forms an RC low-pass with the
pull-up: 10 nF gives about 0.5 ms, which filters contact bounce without
slowing real steps. Don't go far above 100 nF (about 5 ms), or fast turns
start losing steps.

## Development

```
lua5.3 tests/run.lua                                   # metrics, protocol, session, compare
python3 lib/enclab_helper.py --fake mixed --stdout     # synthetic events, no hardware
python3 lib/enclab_helper.py --fake bounce             # feed a running script
```

In fake mode the helper's events never reach `enc()`, so drop rates are left
out.

Device-side Python must run on 3.7 (buster) and 3.9 (bullseye) with only the
standard library.

## License

MIT, see [LICENSE](LICENSE).
