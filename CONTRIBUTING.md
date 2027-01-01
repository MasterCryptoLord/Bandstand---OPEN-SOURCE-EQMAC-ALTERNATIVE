# Contributing to Bandstand

Thanks for stepping up to the stage!

## Report a bug

Open an issue and include:

- your macOS version and Mac model
- the output you were using, such as wired headphones, AirPods or HDMI
- which effects were on, and what you heard

## Send a change

1. Run `./scripts/test.sh`. Every test should pass.
2. Keep pull requests to one change each.
3. Add a test when you change how something sounds.

Code in `Sources/BandstandDSP` runs on the audio thread. It must not allocate memory, take locks, read files or call into Swift.

Please write your own code. Don't paste in code from other equalizers, even open-source ones, because their licenses may not fit this project.
