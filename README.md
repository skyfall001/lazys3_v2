# lazys3

A Ruby script to bruteforce for AWS s3 buckets using different permutations.

# Usage 

```
$ ruby lazys3.rb [options] <target>

    -t, --threads N                  Number of threads (1–10, default: 5)
    -w, --wordlist FILE              Path to bucket prefix wordlist (default: common_bucket_prefixes.txt)
    -q, --quiet                      Suppress progress/info output (only show found buckets)
    -h, --help                       Show this help
 
```

# Authors
- http://twitter.com/nahamsec
- http://twitter.com/JobertAbma

# Changelog 

1.0 - Release
