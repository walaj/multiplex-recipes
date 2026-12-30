# multiplex-recipes

Recipes, scripts and notes for analysing multiplexed tissue images (CyCIF and
similar) in the Wala lab. Each folder is one tool or task, with a README that
says how to run it and what was measured when it was last run.

| Folder | What is in it | State |
|---|---|---|
| [`mcmicro/`](mcmicro/) | Run [MCMICRO](https://mcmicro.org) on a registered OME-TIFF with one command, on a Google Cloud Spot VM that deletes itself, or on a Mac with Cellpose on its GPU (`--mac`) | working, tested on a 299 GB slide |
| [`qc/`](qc/) | Quality-control tools (CyLinter and others) | empty |
| [`tools/`](tools/) | Other tools, one subfolder each | empty |
| [`notes/`](notes/) | Run reports and measurements worth keeping | |

`CLAUDE.md` files hold the context a Claude Code session needs to pick the work
up again: where data and results live, what has been tested, what to ask before doing.
