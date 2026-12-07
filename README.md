# pseudo-run-bench

WIP benchmarking tool for a "beach inspired in florida game".

It replays a 60-second drive on a virtual Xbox controller and logs frame times. Traffic changes between runs, so compare the same stretch of road.

On Windows, install ViGEmBus. The Just a Scratch save and the controller recording are included. The run starts beside the red truck. Open `Run benchmark.cmd` and give it the paths to your LARP executable, game executable, and initialized `7952987A` data folder.

Results go in `logs/`. Run `py -3 tools/analyze-bench.py "logs/YOUR-RUN-meta.json"` for the numbers.
