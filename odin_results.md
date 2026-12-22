# Odin vs Blood vs Baseline CLI Benchmark Results

| Stage | Case | Parity | Odin (ms) | Blood (ms) | Base (ms) | Odin RSS | Blood RSS | Base RSS | vs Blood | vs Base |
|---|---|---|---:|---:|---:|---:|---:|---:|---:|---:|
| Stage 1 (odu) | --json total_bytes | MATCH | 222.7 | 219.4 | 1439.8 | 3.3 MiB | 9.1 MiB | 2.2 MiB | 0.99× | 6.46× |
| Stage 1 (odu) | --no-tui | MATCH | 184.5 | 191.0 | 1147.8 | 3.2 MiB | 9.1 MiB | 2.2 MiB | 1.04× | 6.22× |
| Stage 1 (odu) | --readdir --no-tui | MATCH | 259.3 | 170.5 | 1126.4 | 3.0 MiB | 9.2 MiB | 2.2 MiB | 0.66× | 4.34× |
| Stage 2 (ojq) | select+obj | MATCH | 63.0 | 52.9 | 725.3 | 2.1 MiB | 3.1 MiB | 3.1 MiB | 0.84× | 11.50× |
| Stage 2 (ojq) | -s length | MATCH | 39.7 | 40.9 | 953.4 | 2.0 MiB | 2.9 MiB | 217.8 MiB | 1.03× | 24.01× |
| Stage 2 (ojq) | group_by | MATCH | 71.1 | 1270.1 | 1517.8 | 2.0 MiB | 870.4 MiB | 232.0 MiB | 17.86× | 21.34× |
| Stage 2 (ojq) | \|= update | MATCH | 102.9 | 381.3 | 2982.1 | 2.1 MiB | 3.3 MiB | 3.2 MiB | 3.71× | 28.99× |
| Stage 3 (oawk) | sum col3 | MATCH | 33.0 | 38.3 | 508.0 | 2.2 MiB | 2.9 MiB | 1.3 MiB | 1.16× | 15.39× |
| Stage 3 (oawk) | gsub | MATCH | 44.6 | 161.0 | 677.6 | 2.2 MiB | 3.0 MiB | 1.4 MiB | 3.61× | 15.18× |
| Stage 3 (oawk) | filter+count | MATCH | 36.8 | 36.0 | 746.0 | 2.2 MiB | 2.9 MiB | 1.3 MiB | 0.98× | 20.26× |
| Stage 3 (oawk) | freq map | MATCH | 34.6 | 37.5 | 1337.6 | 2.3 MiB | 2.9 MiB | 1.3 MiB | 1.08× | 38.61× |
| Stage 4 (ofd) | default | MATCH | 38.1 | 39.1 | 49.7 | 5.8 MiB | 6.1 MiB | 18.9 MiB | 1.02× | 1.30× |
| Stage 4 (ofd) | -H -I | MATCH | 294.8 | 329.1 | 301.4 | 6.8 MiB | 6.9 MiB | 21.0 MiB | 1.12× | 1.02× |
| Stage 4 (ofd) | -e odin | MATCH | 24.0 | 29.4 | 40.0 | 5.8 MiB | 6.4 MiB | 19.0 MiB | 1.22× | 1.66× |
| Stage 4 (ofd) | -t l | MATCH | 28.3 | 27.7 | 36.8 | 5.9 MiB | 6.0 MiB | 18.6 MiB | 0.98× | 1.30× |
| Stage 4 (ofd) | -j 1 | MATCH | 35.9 | 44.1 | 81.2 | 2.5 MiB | 3.7 MiB | 13.1 MiB | 1.23× | 2.26× |
| Stage 5 (ogrep) | lit 'proc(' | MATCH | 110.5 | 151.3 | 333.2 | 8.6 MiB | 9.2 MiB | 13.3 MiB | 1.37× | 3.01× |
| Stage 5 (ogrep) | -j1 lit 'proc(' | MATCH | 563.4 | 460.0 | 1103.8 | 3.6 MiB | 5.5 MiB | 5.8 MiB | 0.82× | 1.96× |
| Stage 5 (ogrep) | -c 'error' | MATCH | 121.4 | 105.9 | 152.4 | 8.0 MiB | 7.9 MiB | 13.0 MiB | 0.87× | 1.26× |
| Stage 5 (ogrep) | -j1 -c 'error' | MATCH | 858.2 | 622.5 | 652.4 | 3.6 MiB | 5.0 MiB | 5.7 MiB | 0.73× | 0.76× |
| Stage 5 (ogrep) | -l 'error' | MATCH | 109.3 | 112.8 | 155.2 | 7.7 MiB | 7.4 MiB | 12.6 MiB | 1.03× | 1.42× |
| Stage 5 (ogrep) | 3-way alt | MATCH | 121.7 | 146.2 | 142.5 | 7.6 MiB | 7.9 MiB | 13.2 MiB | 1.20× | 1.17× |
| Stage 5 (ogrep) | --files | MATCH | 29.2 | 30.9 | 39.4 | 4.2 MiB | 6.3 MiB | 14.9 MiB | 1.06× | 1.35× |
| Stage 5 (ogrep) | -P lookahead | MATCH | 172.8 | 236.0 | 443.4 | 9.0 MiB | 9.0 MiB | 13.3 MiB | 1.37× | 2.57× |
| Stage 5 (ogrep) | -P lookbehind | MATCH | 149.1 | 134.1 | 463.9 | 9.0 MiB | 8.9 MiB | 13.4 MiB | 0.90× | 3.11× |
| Stage 5 (ogrep) | -P backref | MATCH | 109.0 | 231.4 | 144.8 | 7.9 MiB | 8.7 MiB | 13.2 MiB | 2.12× | 1.33× |
| Stage 5 (ogrep) | -j1 -P backref | MATCH | 529.7 | 972.1 | 739.0 | 3.5 MiB | 5.2 MiB | 6.0 MiB | 1.84× | 1.40× |
| Stage 5 (ogrep) | -z ERROR | MATCH | 47.5 | 131.9 | 58.3 | 3.1 MiB | 4.3 MiB | 5.2 MiB | 2.78× | 1.23× |

## Hyperfine (mean ms; `hyperfine --warmup 3 --runs 10`)

| Stage | Case | Odin (ms) | Blood (ms) | Base (ms) | vs Blood | vs Base |
|---|---|---:|---:|---:|---:|---:|
| Stage 1 (odu) | --json total_bytes | 289.7 | 315.3 | 1913.1 | 1.09× | 6.60× |
| Stage 1 (odu) | --no-tui | 146.6 | 317.0 | 1321.4 | 2.16× | 9.02× |
| Stage 1 (odu) | --readdir --no-tui | 330.1 | 257.1 | 1389.1 | 0.78× | 4.21× |
| Stage 2 (ojq) | select+obj | 39.0 | 44.1 | 1119.5 | 1.13× | 28.67× |
| Stage 2 (ojq) | -s length | 52.2 | 38.3 | 905.8 | 0.73× | 17.36× |
| Stage 2 (ojq) | group_by | 62.3 | 1526.9 | 1147.6 | 24.51× | 18.42× |
| Stage 2 (ojq) | \|= update | 74.9 | 244.5 | 2188.9 | 3.27× | 29.24× |
| Stage 3 (oawk) | sum col3 | 23.5 | 26.8 | 402.5 | 1.14× | 17.10× |
| Stage 3 (oawk) | gsub | 26.8 | 102.5 | 668.9 | 3.83× | 24.95× |
| Stage 3 (oawk) | filter+count | 27.1 | 30.1 | 523.9 | 1.11× | 19.33× |
| Stage 3 (oawk) | freq map | 11.9 | 36.8 | 479.5 | 3.10× | 40.36× |
| Stage 4 (ofd) | default | 21.8 | 16.4 | 30.7 | 0.75× | 1.41× |
| Stage 4 (ofd) | -H -I | 227.0 | 177.4 | 240.4 | 0.78× | 1.06× |
| Stage 4 (ofd) | -e odin | 16.1 | 11.1 | 29.5 | 0.69× | 1.83× |
| Stage 4 (ofd) | -t l | 17.3 | 15.5 | 18.9 | 0.89× | 1.09× |
| Stage 4 (ofd) | -j 1 | 14.7 | 20.4 | 49.6 | 1.38× | 3.36× |
| Stage 5 (ogrep) | lit 'proc(' | 86.1 | 89.1 | 234.7 | 1.03× | 2.73× |
| Stage 5 (ogrep) | -j1 lit 'proc(' | 503.2 | 515.8 | 850.4 | 1.02× | 1.69× |
| Stage 5 (ogrep) | -c 'error' | 88.1 | 79.1 | 118.9 | 0.90× | 1.35× |
| Stage 5 (ogrep) | -j1 -c 'error' | 371.8 | 297.0 | 460.3 | 0.80× | 1.24× |
| Stage 5 (ogrep) | -l 'error' | 79.0 | 87.5 | 108.3 | 1.11× | 1.37× |
| Stage 5 (ogrep) | 3-way alt | 104.4 | 82.9 | 119.4 | 0.79× | 1.14× |
| Stage 5 (ogrep) | --files | 11.5 | 18.7 | 97.8 | 1.62× | 8.48× |
| Stage 5 (ogrep) | -P lookahead | 258.6 | 163.2 | 704.9 | 0.63× | 2.73× |
| Stage 5 (ogrep) | -P lookbehind | 120.0 | 349.7 | 546.7 | 2.91× | 4.55× |
| Stage 5 (ogrep) | -P backref | 79.4 | 776.5 | 280.9 | 9.78× | 3.54× |
| Stage 5 (ogrep) | -j1 -P backref | 825.6 | 4286.9 | 2678.6 | 5.19× | 3.24× |
| Stage 5 (ogrep) | -z ERROR | 74.2 | 277.8 | 81.1 | 3.74× | 1.09× |
