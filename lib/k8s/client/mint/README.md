# The Mint connection layer

How this library holds its connections to a cluster: what is fixed, what
follows from that, who promises what to whom, and what is known not to
be covered.

The layer is three modules:

- `K8s.Client.Mint.ConnectionRegistry` decides which connection a
  request is given.
- `K8s.Client.Mint.HTTPAdapter` is one process per connection. It owns
  the socket.
- `K8s.Client.Mint.Request` is the bookkeeping for one request on a
  connection.

`K8s.Client.MintHTTPProvider`, one directory up, is the caller's side:
it asks the registry for a connection, starts a request on it and
collects the response.

## Constraints

A constraint here is something the code's shape makes impossible to
state, not a rule the code checks.

1. **A connection the registry opened is current, retiring or stopped.**
   The registry has two tables and a connection process is in at most
   one of them. There is no way to record a live connection the registry
   does not hold.
2. **One current connection per connection details.** The current table
   is a map from connection details (scheme, host, port, options) to one
   entry. The entry is a single `HTTP/2` connection, or a pool of
   `HTTP/1` connections.
3. **Retiring is by identity.** The retiring table is a map from the
   connection's process to the details it served. Any number of
   connections can be retiring for the same details.
4. **There is one registry process.** Every change to either table is
   one message handled by it, so that movement is atomic.

## Properties these induce

- **No lost connections.** A connection that is alive is in a table, so
  something can still tell it to close. Before the two tables, a
  connection that was replaced stayed open with nothing using it until
  the server closed it.
- **A connection's state only moves forward**: current, then retiring,
  then stopped. A fact about one connection ("it no longer takes
  requests", "its process stopped") stays true once true. Such a fact
  can reach the registry late, twice or out of order and the result is
  the same.
- **The only question whose answer changes** is "which connection is
  current for these details". It is answered in one place, the
  registry, from the current table.
- **The retiring table is a signal.** One or two entries is ordinary
  handover. A count that keeps growing means connections are being
  stood down faster than they finish.

## Promises

Who relies on whom. These are kept by code, and can be broken by a
change that leaves the constraints intact. "Promise" is meant in the
sense of Promise Theory (Burgess and Bergstra, "Promise Theory:
Principles and Applications", 2014): a statement an agent makes about
its own behaviour, which others may rely on and none can impose.

| From | To | Promise |
|----|----|----|
| Registry | Callers | A request is given the current connection, or a new one when there is none. Looking up and creating is one step: callers arriving together get the same connection. |
| Callers | Registry | A report that a connection no longer takes requests names that connection's process, not only its details. |
| Registry | Connections | A connection is stood down at most once, and never made current again. |
| Connection | Registry | A stood-down connection closes itself once it carries no requests. |
| Connection | Callers | A request never exits its caller. When the connection closes, is cancelled, or stops, the caller receives `{:error, %K8s.Client.HTTPError{}}` and then `:done`. |
| Connection | Callers | A request the caller abandons (the caller's process stops) is cancelled. |
| Erlang runtime | This layer | Messages from one process to another arrive in the order they were sent. |

The last one is taken on trust. The others have tests (see "Tests").

## How it is put together

### Getting a connection

`ConnectionRegistry.checkout/1` asks the registry process for the
current connection. If there is none, the registry connects once to
learn whether the server speaks `HTTP/2`, closes that connection, and
starts either one `HTTPAdapter` (`HTTP/2`) or a pool of them (`HTTP/1`,
10 with up to 20 more) under `K8s.Client.Mint.ConnectionSupervisor`. It
monitors what it started.

The caller then asks the connection whether it still takes requests.
If it does not, the caller reports it with `stand_down/2` and asks
again.

### The three transitions

Each is one message to the registry.

- **Stand down** (`{:stand_down, details, pid}`): if `pid` is the
  current connection for `details`, it moves to retiring and is told to
  drain. If it is not, nothing happens.
- **Stop** (the monitor's `:DOWN` for `pid`): `pid` leaves whichever
  table holds it.
- **Lookup** (`{:get_or_open, details}`): the current entry, created
  when absent.

A pool is never stood down. It leaves the current table when its
process stops.

### What a connection does on its own

- **Drains.** Once stood down it closes when its last request ends. A
  watch keeps it open for as long as the watch runs.
- **Pings** (`HTTP/2`). On every health check it sends a ping and closes
  itself if no reply comes within the ping timeout. A connection can die
  without its socket being closed; a ping is the only thing that shows
  it. A connection the server has told to stop is not pinged.
- **Ends a request on an error from the server**, such as a stream
  reset. No `:done` follows an error, so it supplies one.
- **Cancels a request** whose caller stopped waiting (`recv_timeout`)
  or stopped altogether. On `HTTP/2` only that request is cancelled; an
  `HTTP/1` connection can only give a request up by closing.

### Limits

| Setting (`config :k8s, ...`) | Limits | Default |
|----|----|----|
| `connect_timeout` | Opening a connection | The HTTP client's (30 s) |
| `recv_timeout` | The wait for the next part of a response to a read or a write. Streams and watches are limited only when the option is passed. | `:infinity` |
| `ping_interval` | Time between pings, and between health checks | 30 s; `false` for no pings |
| `ping_timeout` | The wait for a ping's reply | 15 s |

`recv_timeout` limits silence, not total time: a response that keeps
arriving is not cut off.

## The analysis behind the two tables

The registry is specified by a statement that is not monotone: "all new
requests for these details use one live connection, replaced when it no
longer takes requests". "One" and "replaced" both take something back.
By the CALM theorem (Hellerstein and Alvaro, "Keeping CALM: When
Distributed Consistency Is Easy", 2019) such a statement needs a point
of coordination, and anything monotone does not. The registry process
is that point. The question for each message is whether the part of it
decided away from the registry is monotone.

| Fact | Monotone |
|----|----|
| "Connection P no longer takes requests" (the server said stop, the socket closed, or the process stopped) | Yes. True from then on. |
| "P is the current connection for details D" | No. Taken back at every replacement. |
| "Whatever is current for D no longer takes requests" | No. Depends on when it is read. |

The defect this layer had came from sending the third kind. A caller
that found P unusable told the registry to forget "D", and the monitor's
notice that P had stopped was applied as "forget D". Both were decided
away from the registry, on a view that could be out of date on arrival,
and applied authoritatively. A replaced connection stops some
time after its replacement is registered under the same details, so its
stopping removed the replacement. The replacement stayed open and
unused, the next request opened another, and the same happened again
when the unused one was closed by the server: a new connection every
few seconds, for as long as the process ran.

Both messages now carry the first kind of fact, and the registry draws
the conclusion: forget D only if D still maps to P.

### Orderings

Two callers find P unusable. Each sends a stand-down `s` and then a
lookup `g`. A caller's own two messages keep their order, so `s1`
precedes `g1` and `s2` precedes `g2`.

| Arrival order | Forgetting by details | Forgetting by process |
|----|----|----|
| s1, s2, g1, g2 | One new connection | One new connection |
| s1, g1, s2, g2 | s2 removes the new one; g2 opens a second; the first is left open | s2 does nothing; g2 is given the same one |
| s1, g1, g2, s2 | s2 removes the one both use; the next caller opens another | s2 does nothing |

The notice that P stopped can arrive anywhere in these. By process, it
changes nothing unless P is still in a table. Every ordering ends the
same way: one new connection, current for D.

### What the argument rests on

1. Messages between two processes keep their order. The runtime's
   promise.
2. A connection's process is registered once and never again. Tested.
3. Looking up and creating is one handler. Tested.

The orderings above were worked through by hand for two callers. They
were not model-checked. The random-sequence test is the nearest thing
to that: it applies requests, held requests, stand-downs, late
stand-downs and stops in random order and checks the tables after each.

## Known limits

- **"No answer" is treated as "no longer takes requests".** A caller
  asks a connection whether it takes requests and waits 5 seconds. No
  answer is read as no. That is an inference from silence, not a fact,
  and it can be wrong: the connection may only be slow. It is kept
  because the other reading leaves every caller waiting on a connection
  that may never answer. The cost of a wrong guess is one connection
  that drains and closes; it cannot repeat.
- **A draining connection has no deadline.** It lives as long as its
  longest request.
- **A registry restart empties both tables.** The connection processes
  are under a different supervisor and survive it, unknown to the new
  registry. Constraint 1 holds for the life of a registry process, not
  across its restart.
- **Opening a connection happens inside the registry process**, twice
  for each new connection. While it runs, every other lookup waits.
  `connect_timeout` bounds the wait.
- **`HTTP/1` connections are not pinged.** The protocol has no ping.
- **Websocket requests** (`exec`, `connect`) wait without limit for the
  upgrade and for frames, and are not covered by `recv_timeout`.
- **A request made on a connection in the moment it closes** returns an
  error. Nothing here retries; that is the caller's decision.

## Tests

`test/k8s/client/mint/connection_registry_test.exs` holds the
constraints and the registry's promises, against a local `HTTP/2`
server:

- 50 first requests at the same time open one connection.
- A stood-down connection is never current again.
- A connection that stops is forgotten by whichever table held it.
- A stood-down connection closes at once when idle, and after its last
  request otherwise.
- A retiring connection that stops later leaves its replacement current.
- A late second stand-down leaves the replacement current.
- A random sequence of operations, with these checked after every step:
  at most one current connection, none in both tables, and the live
  connection processes are exactly the current and retiring ones.

Putting either defect back makes this file fail.

`test/k8s/client/mint_http_provider_test.exs` holds the connection's
promises to callers, over `HTTP/1` and `HTTP/2`: errors where there
used to be exits, the limits, cancellation, pings against a connection
that goes silent, and a request the server resets.
