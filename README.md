# Mitosis

**A busy server splits into two while its clients stay connected.** Mitosis forks a running [virtax](https://github.com/boxd-sh/virtax) machine and gives the copy half of the open TLS connections. The clients don't reconnect, and the server's code doesn't change.

A load balancer can only send *new* connections to a new server. The ones already open stay where they are, on the server that is overloaded. A fork copies the open connections too, but then two machines hold every one of them. Mitosis decides which machine owns which connection, and makes the other one forget it.

[Video, 2:29](https://youtu.be/C6m-wg2a1_k): a real automatic split, replayed from the client's packet capture. It shows a run of 28 December, before the [bug described below](#a-bug-the-tests-found) was found and fixed, and its figures are those of [that one run](https://github.com/Ramy888/virtax-lab/actions/runs/52379579475).

## What was measured

From [one run of every test](https://github.com/Ramy888/virtax-lab/actions/runs/53216114410), and [32 more of the 1,000-connection test](https://github.com/Ramy888/virtax-lab/actions/runs/53216124762), on virtax 0.1.23 inside GitHub's free runners:

| Connections | Splits | Answers with the right bytes | Reconnects | Requests handled twice | Traffic held for |
|---|---|---|---|---|---|
| 8 downloads | 5 | 40 of 40 | 0 | not counted | 0.7-1.0 s |
| 100 mixed | 2 | 200 of 200 | 0 | 0 | 0.5-0.7 s |
| 1,000 mixed | 70, on 35 runners | 70,000 of 70,000 | 0 | 0 | 0.8-4.1 s |

- "Mixed" is 60% downloads, 20% uploads and 20% idle connections that ask again after the split. 34 of the 70 splits are the `hard` test: many requests are still unread when it splits, and the server works between reading a request and acting on it.
- A saturated single-threaded server gained nothing from a second processor (1.01x) and **1.91x** from being split.
- Splitting is automatic: `auto.sh` leaves a lightly loaded server alone, and splits it after its one thread has been at least 90% busy for three seconds in a row.

**What clients notice** is a pause. This is the median, over the downloads, of the longest gap between two pieces of data:

| Connections | Without a split | With a split |
|---|---|---|
| 100 | 0.8 s | 1.3-1.7 s |
| 1,000 | 1.7-2.7 s | 3.0-11.2 s, typically 7 s |

The 1,000 row is from the 32 splits of the longer run that are not the `hard` test.

At 1,000 connections most of the pause comes after the split. Once a machine has been captured, the first write to each 4 KiB page of its memory makes a copy of that page. On these runners, which are virtual machines themselves, that took 137-235 µs a page, against about 1 µs or less before the capture.

## How it works

```
clients ──> balancer ──IPIP──> server
            nftables ──IPIP──> copy      both hold the same service address
```

The clients talk to the balancer's address. It rewrites addresses without ending any TCP or TLS connection, and one nftables map says which machine owns each client's connection. A split goes like this:

1. **Hold.** The balancer drops the packets of half the connections, both ways. TCP will send them again.
2. **Stop.** The server's thread is stopped with `ptrace` at the moment it is about to read from a socket or wait for one, so that no request is half handled. A helper notes which client each of its sockets belongs to.
3. **Fork.** `vx machine capture`, a copy of the disk, and `vx machine create --point`. The copy has the same memory, sockets and TLS keys, and an address of its own.
4. **Let go.** In the copy, a helper takes the server's sockets with `pidfd_getfd` and disconnects those that stay with the original. Unread bytes go with them, and no packet is sent. The copy then runs on.
5. **Commit.** One nftables transaction gives the held connections to the copy and shares new ones between the two.
6. **Let go again.** The original disconnects the connections that moved, and runs on.

If the fork fails, the hold is released and the original carries on with all its connections.

The balancer also enforces ownership: if a machine speaks on a connection that isn't its own, its packet is refused with a reset that only that machine sees.

## How it is checked

- **Bytes:** each answer is compared, by SHA-256, with a keystream that the client works out for itself.
- **Connections:** the client's own packet capture counts every connection opened and every reset. It also shows which machine sent each packet, because the balancer gives each one a different TTL.
- **Requests:** both machines log every request they act on. One that is in both logs fails the test.
- **The tests themselves:** `control.sh` takes a rule away and must then fail for the right reason. Without the ownership rule, the original's late packets are seen. Without the letting go, 46 requests were handled twice in this run, and 325 in an earlier one.

## A bug the tests found

The first version passed every test, with no request handled twice, and this page reported that from one run. A later run of the same code failed. Repeated, that version handled one request twice in **4 of 44 splits** of 1,000 connections ([0 of 4](https://github.com/Ramy888/virtax-lab/actions/runs/52379579475), [2 of 4](https://github.com/Ramy888/virtax-lab/actions/runs/53187982881), [2 of 36](https://github.com/Ramy888/virtax-lab/actions/runs/53214458771)). Clients still got the right bytes. There were two gaps:

- **The server could be stopped in the middle of a request.** Then both machines finished it. In the `hard` test, [2 of 8 splits](https://github.com/Ramy888/virtax-lab/actions/runs/53215539393) failed this way. Now it is stopped between two requests, and 0 of 50 did.
- **Dead connections were skipped.** A connection could be reset or time out after the fork, before a machine had let go of it. It no longer said whose it was, so it was left alone, and Linux still gives a program what arrived before a reset. The original often let go of fewer than the 500 it should have. Now the owner of each connection is noted when the server is stopped, the copy is born knowing it, and the test fails if the original misses one.

With both closed, **none of 102 splits** of 1,000 connections did it ([32](https://github.com/Ramy888/virtax-lab/actions/runs/53215513921), [64](https://github.com/Ramy888/virtax-lab/actions/runs/53216124762) and [6](https://github.com/Ramy888/virtax-lab/actions/runs/53216114410)). That is not proof that it can't happen. The `hard` test stays in the suite.

## Run it

**On GitHub:** fork this repository, turn on Actions, and run the `lab` workflow. It takes a few minutes and needs no server.

**On a server you can throw away:** x86-64 with `/dev/kvm`, kernel 6.17 or later, systemd and `sudo` without a password. Tested on Ubuntu 26.04 only.

```sh
./install.sh       # a single-node virtax; it changes the host's network settings
export PATH="$HOME/.local/bin:$PATH"
export VIRTAX_API=$(ip -4 route get 1.1.1.1 | sed -nE 's/.* src ([^ ]+).*/\1/p') VIRTAX_API_KEY=$(cat .virtax-state/api-key)
./auto.sh          # a crowd arrives, and the server splits itself
./crowd.sh 1000    # 1,000 connections, split twice
./crowd.sh 1000 hard
```

Each test expects a fresh install, as on GitHub, where every one has a runner to itself.

| File | What it is |
|---|---|
| `lib.sh` | the split itself (`split_off`) and the automatic trigger (`watch_and_split`) |
| `balancer/bal.py` | who owns which connection, in nftables |
| `guest/own.py` | runs beside the server: stops it, and lets go of connections |
| `guest/server.js`, `guest/client.js` | the test server, and the client that checks it |

## Limits

- It suits servers that are **identical replicas**. Whatever the server holds in memory exists twice after a split, and its timers run in both.
- The server must handle requests on **one thread**, finishing with what it has read before it reads again, as Node.js does here. One that leaves a request waiting, for a database for example, could still act on it in both machines.
- Finding the moment to stop relies on x86-64 system call numbers.
- Connections the server itself opened, to a database for example, are not handled.
- The pause at 1,000 connections is long, for the reason above. More than 1,000 has not been tested, nor has splitting a copy again.
- The balancer is one machine, with no spare.

## Built during the hackathon

Everything in this repository was written during the virtax holiday hackathon, from 27 December 2026. It uses virtax, nftables, Node.js and Python's standard library as they are.

## License

[MIT](LICENSE)
