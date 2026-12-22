# Blood CLI Tools Parity & Benchmark Results

| Suite | Case | Parity | Blood (ms) | Baseline (ms) | Blood RSS (MiB) | Base RSS (MiB) | Speedup |
|---|---|---|---:|---:|---:|---:|---:|
| bfd vs fd | bfd default | MATCH | 18.7 | 38.7 | 6.2 | 21.3 | 2.07× |
| bfd vs fd | bfd -H -I | MATCH | 153.6 | 203.9 | 7.0 | 20.7 | 1.33× |
| bfd vs fd | bfd -e odin | MATCH | 16.9 | 25.8 | 6.5 | 19.9 | 1.52× |
| bfd vs fd | bfd -t l | MATCH | 15.9 | 24.5 | 6.0 | 19.4 | 1.54× |
| bfd vs fd | bfd -j 1 | MATCH | 22.6 | 42.0 | 3.7 | 13.0 | 1.85× |
| bdu vs du | bdu --no-tui | MATCH | 155.2 | 877.2 | 9.0 | 2.1 | 5.65× |
| bjq vs jq | bjq select+obj | MATCH | 49.9 | 913.6 | 3.1 | 3.1 | 18.32× |
| bjq vs jq | bjq -s length | MATCH | 30.9 | 402.5 | 2.9 | 217.2 | 13.01× |
| bjq vs jq | bjq group_by | MATCH | 787.8 | 1100.3 | 870.2 | 232.5 | 1.40× |
| bjq vs jq | bjq |= update | MATCH | 270.5 | 2079.4 | 3.3 | 3.2 | 7.69× |
| bawk vs awk | bawk sum col3 | MATCH | 26.2 | 396.4 | 2.8 | 1.3 | 15.10× |
| bawk vs awk | bawk gsub | MATCH | 105.1 | 518.4 | 3.0 | 1.4 | 4.93× |
| bawk vs awk | bawk filter+count | MATCH | 36.4 | 521.1 | 2.9 | 1.3 | 14.30× |
| bawk vs awk | bawk freq map | MATCH | 38.6 | 551.8 | 2.9 | 1.3 | 14.30× |
