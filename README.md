# Nuclear Control

OpenComputers program for **vacuum reactors** ("vacnukes") in **GregTech: New Horizons 2.9+**.

- **Racks of servers run the reactors**, one server per four. Each server swaps coolant and rods and protects its own reactors.
- **One coordinator computer** reads the LSC and the vacuum freezer, decides how many reactors run, and shows everything on its screen and on AR glasses.

Safety never depends on the coordinator or the network. Every server shuts its own reactors down on heat or coolant problems, even if it never hears from the coordinator again.

## What it does

- **One fixed layout.** Every reactor must match the vacuum reactor grid below. Anything else (a wrong item, a cell where a rod belongs, mixed fuels) is a **layout fault**: the reactor stops and nothing is moved automatically.
- **Coolant first.** Cells are swapped with `transposer.swap`, so a coolant slot is never empty, before their durability drops below 30%. Hot cells go back into ME (or a hot-cell chest) for the vacuum freezer. Each cell's wear rate is measured, and the next check is timed from it.
- **Coolant problems stop the reactor:** an empty cell slot stops it at once, and so does a cell that can't be swapped before it would burn out.
- **Fuel rods** are swapped when depleted, a few per loop, so a full 40-rod refuel never delays coolant work.
- **Heat:**
  - **Hot designs (MOX, HD Plutonium):** the preheated hull must never rise. Each reactor's steady heat is learned and saved. A rise of more than 30 heat units, or reaching 99.5%, trips the reactor, and it stays off until you reset it.
  - **Cold designs:** they trip above 5% hull heat.
- **Balancing:** the coordinator aims for 60% charge. The drain comes from the LSC's own EU out (averaged over a minute, so bursty machines don't matter), and what a reactor really delivers is learned from the LSC's EU in, cable losses included. At the target it runs just enough reactors to cover the drain; away from it, it also makes up the missing (or extra) EU within 2 minutes. Everything runs at 50%, nothing at 70%. It jumps straight to the number needed (2 -> 7), in a fixed order: more reactors within 5 s, fewer only after 20 s, only while the LSC is still charging, and only with half a reactor to spare. Above 90% charge everything holds until 80%.
- **If the coordinator goes silent,** workers keep their last orders for 5 minutes, then switch everything off.
- **AR glasses HUD:**
  - your LSC power bar
  - a strip of reactor dots (top middle) with fuel % under each
  - supply and balancing lines
  - a blinking banner for the most important problem, also sent to you as a private chat message

## The layout and supported designs

```
row 1: C R R R C R R C R       R = quad fuel rod (40)
row 2: R R C R R R R C R       C = coolant cell  (14)
row 3: C R R R R C R R R
row 4: R R R C R R R R C       transposer slot = (row - 1) * 9 + column
row 5: R C R R R R C R R
row 6: R C R R C R R R C
```

The design is detected per reactor from its rods and cells (numbers from the GTNH wiki "Vacuum Reactor" page):

| Design | Rod | Cell | Hull | Cell life | Servers needed for 16 reactors |
| --- | --- | --- | --- | --- | --- |
| Thorium | Thorium Fuel Rod (Quad) | He Coolant Cell (360k) | cold | 1770 s | 4 (could be 1) |
| Uranium | Uranium Fuel Rod (Quad) | He Coolant Cell (360k) | cold | 442 s | 4 (could be 1) |
| **MOX** | MOX Fuel Rod (Quad) | He Coolant Cell (360k) | **hot 99%** | 442 s | 4 (could be 1) |
| HD Plutonium | HD Plutonium Fuel Rod (Quad) | Sp Coolant Cell (540k) | hot 99% | 664 s | 4 (could be 1) |
| HD Plutonium | HD Plutonium Fuel Rod (Quad) | He Coolant Cell (360k) | hot 99% | 443 s | 4 (could be 1) |
| Excited Uranium | Ex Uranium Fuel Rod (Quad) | Sp Coolant Cell (1080k) | cold | 83 s | 4 |
| The Core | The Core | Sp Coolant Cell (1080k) | cold | 15 s | 4 (the limit) |
| The Core | The Core | Neutronium Heat Capacitor (1G) | cold | 13734 s | 4 (could be 1) |

Every OpenComputers call to a reactor or transposer costs one game tick, so one server manages about 20 calls per second. Four reactors per server leaves room even for The Core.

## Hardware

### Each reactor (16 per block)

```
 [ ME INTERFACE ] - TRANSPOSER - cable to the server
                        |
                [ REACTOR CHAMBER ] - ADAPTER
```

- **One transposer** touching the reactor chamber and **one ME interface**, and no other inventory. The interface must be the only inventory next to the transposer; that is how the worker knows to use its slots like this:

  | Interface slot | Configure | Used for |
  | --- | --- | --- |
  | 1-4 | fresh coolant cells | cells are swapped in from here |
  | 5-8 | nothing | dump: hot cells and depleted rods go here, and the interface passes them into ME |
  | 9 | fuel rods, 40 | rods are taken from here |

  The slot numbers can be changed in `worker.interfaceSlots`. Hot cells end up in ME, so the vacuum freezer gets them from there (an export bus or a pattern).

  An interface shows at most four fresh cells at a time, so a reactor may start with four in reach (`coolant.reserve` is capped at the number of cell slots); ME refills them within a second or so. That is plenty for MOX, where swaps are spread out. The Core, with every cell due within seconds of the others, would want more cell slots or the three-chest setup.
- **Instead of an interface,** three separate inventories still work: rods, fresh cells, hot cells. The worker tells them apart by their contents. Avoid drawers and barrels.

- **One adapter** touching the same reactor.
- **Remove any old redstone control** from the reactors (LSC cut-off, timers). The program switches reactors itself, and a redstone signal would override it. A reactor that ignores the off command is reported on the screen.

### Each rack (one per reactor block)

- **Server rack** with **4 tier-3 servers**, one per four reactors. Each server has:
  - tier-3 CPU and memory
  - a hard disk prepared as below
  - an EEPROM with the Lua BIOS
  - a **wireless network card**

  No component buses are needed: four reactors are 8 components plus about 5 for the server itself, and the CPU alone addresses 16.
- **Each server's four reactors on their own cable,** leaving the rack from that server's side. In the rack's GUI, connect each server to a different side. Nothing else may touch that cable: everything on it counts toward the server's component limit, and a server with too many components refuses to run.

### Coordinator (one for everything)

- **Computer:** tier-3 case, CPU, memory and graphics card, a tier-3 screen with keyboard, a hard disk, and a **wireless network card**. If it is also your install computer, an **internet card** too.
- **Adapter on the LSC controller** (the MFU upgrade reaches up to 16 blocks).
- **Adapter on the vacuum freezer controller.** Several freezers are fine.
- **Glasses terminal** with your AR glasses linked to it. Another player can link to the same terminal.

Tier-2 wireless cards reach 400 blocks. Racks further away (or in another dimension) need linked cards instead.

## Installation

The program is the `nc` folder. Every disk gets the whole folder; `nc-install` decides what the machine does. `nc-get` downloads it from GitHub, so you never copy files by hand.

### 1. Get `nc-get` onto the install computer

The install computer is the one where you prepare the disks; it can be the coordinator. It needs an **internet card**. The servers don't: they get their disks ready-made.

Once, on that computer:

    wget https://raw.githubusercontent.com/TheAshenWolf/GTNH-OC-Nuclear-Control/development/nc-get.lua /home/bin/nc-get.lua

`/home/bin` is on OpenOS's command path, so from now on it is just `nc-get`, from any folder. No alias needed.

`nc-get` alone downloads (or updates) the program into `/home/nc`. Nothing is written unless every file downloaded, so a broken connection can't leave half an update. It keeps your edited `config.lua`; `nc-get -c` replaces it with the repository's. `--branch=name` downloads another branch.

### 2. Prepare the worker disks

On the install computer, for each server:

1. Put a blank hard disk into the computer.
2. Run `install` (OpenOS's installer) and pick the new disk, to put OpenOS on it.
3. Find where the new disk is mounted with `ls /mnt`; each disk is listed by the start of its address.
4. Run:

       nc-get worker /mnt/1a2/

   This downloads the latest version, copies it onto the disk and sets it to start at boot (as an OpenOS `rc` service, so it works without a screen). `/home/nc/nc-install worker /mnt/1a2/` does the same without downloading.
5. Take the disk out and put it into a server, together with an EEPROM and the wireless card.

All worker disks are identical. On its first start, a worker finds its reactors by itself:

- **Pairing:** it matches each transposer to the adapter on the same reactor. When reactors look identical, it switches them off and moves one rod out and back to tell them apart.
- **Sides:** an interface (the only inventory next to the transposer) is used for everything. Three separate inventories are recognised from their contents.

The result is saved, and pairing only runs again when the hardware changes. Reactors stay **off** until the coordinator answers.

### 3. Set up the coordinator

On the coordinator computer (if it isn't the install computer, give it `nc-get` the same way, or a disk prepared with `nc-get coordinator /mnt/…`):

    nc-get coordinator

Then reboot. It listens for workers, and begins balancing.

### Updating

Push to GitHub, then on the coordinator stop the program (Q) and run:

    nc-get push

It updates the coordinator's own copy, then sends the program to every worker over the network. Each worker stages the files, installs them only when all arrived complete, and restarts; `nc-push` lists which worker answered and how. Then reboot the coordinator. Workers keep their own `config.lua`; `nc-get push --config` sends the coordinator's to all of them. `/home/nc/nc-push` sends what is already in `/home/nc` without downloading. Learned state (pairing, hull heat, fleet order) stays on each disk.

A worker only takes an update from the coordinator it gets its orders from (remembered in `worker-coordinator.lua`). A worker installed before network updates existed ignores it: update that disk once by hand, through the install computer with `nc-get worker /mnt/…`.


GitHub caches raw files for a few minutes, so an update pushed just now may still download the previous version.

### 4. First-time checks in game

A few things could not be verified outside the game. `nc-inspect` shows all of them without changing anything. Run it on a worker through a Terminal Server and Remote Terminal, or on any computer cabled to a reactor's transposer and adapter:

- **The layout lines up.** `expected | found` must match, which proves the slot numbering.
- **Items are recognised:** no `?` and no "unknown item". If one isn't, adjust the name patterns at the top of `lib/nc/design.lua`.
- **Cells show a durability** percentage, not "no durability". Without it a worker can't run the reactor and reports a layout fault.
- **`getSlotInfo(0,0)` names the top-left cell.** Automatic pairing relies on it.
- **The interface slots read right.** `nc-inspect` lists the interface slot by slot with its role: cells in 1-4, rods in 9, 5-8 empty.
- **The dump works.** Run one reactor briefly and watch a swap: the hot cell must land in a slot 5-8 and then vanish into ME. If the worker reports "hot cell left in interface slot", the transposer couldn't put it into the dump.

## Using it

### Coordinator screen

- A card per reactor: state, hull heat, fuel, coolant, stock.
- **Click a card** to disable or enable that reactor; disabled reactors never run.
- **A reactor in HEAT TRIP: click it twice within 5 s** to reset it. Check why it tripped first.
- **Arrow keys** change page; **Q** quits. Workers then keep their last orders for 5 minutes before switching everything off.

### HUD

- **Dots:**
  - grey: off (standby, power hold, disabled)
  - green: running
  - amber: needs attention (low stock, hull heat creeping up)
  - red: fault, blinking when dangerous
- **Number under a dot:** fuel % of its rods. While the hull heat is rising, it shows the heat in amber or red instead.
- **Line 1:** running reactors, reactor EU/t, and how many reactors the load needs.
- **Line 2:** fresh rods in stock and how long they last at the current burn rate, fresh cells, freezer state. Reactors that all report the same stock are counted as one shared (ME) inventory. With interfaces this is what the interfaces hold (40 rods, 4 cells), not what is left in ME.
- **Banner, in priority order:** worker offline, heat trip, coolant fault, layout fault, reactor offline, then maintenance on the LSC or vacuum freezer.

### What the states mean

| State | Meaning | What to do |
| --- | --- | --- |
| RUNNING / STANDBY | fine; standby = not needed right now | - |
| NO RESERVE | fewer than 14 fresh cells (with an interface: its 4 cell slots aren't all filled); it won't start | check the freezer and the fresh cells in ME |
| HEAT TRIP | hull rose above its steady heat, or reached the ceiling | find the cause, then double-click to reset |
| COOLANT | a cell slot was empty, or a cell couldn't be swapped in time | get fresh cells into ME / make room for hot cells; clears by itself |
| LAYOUT | contents don't match the grid, or an item isn't recognised | fix the reactor by hand; `nc-inspect` shows details |
| OFFLINE | the adapter or transposer can't be reached | check the cable and the server |
| LOST | the worker (server) stopped reporting | check the server |

## Configuration

Everything is in `nc/config.lua`, commented, and shared by workers and the coordinator. The settings you're most likely to change:

- **Balancing:** `coordinator.stopAt` / `resumeAt`, `coordinator.balancer` (`"optimizer"` or `"threshold"`), `optimizer.targetPct`, `optimizer.bandPct` (how far from the target all or none run), `optimizer.catchUpSeconds` (how fast the charge is brought back) and `optimizer.drainAverageSeconds`.
- **Coordinator silence:** `worker.coordinatorTimeoutSeconds`, how long workers keep their orders without it.
- **Coolant and heat:** `coolant.replaceBelowDurability` (0.30) and `heat.hotRiseTolerance` (30).
- **HUD:** everything under `hud`. The power bar options match GTNH-PowerDisplay's `config.lua`.

Change the config on the coordinator and send it with `nc-get push --config` (or `/home/nc/nc-push --config`), or change it on every disk by hand, then restart the machines.

## Files

| File | |
| --- | --- |
| `nc-worker.lua` | worker (started by the rc service) |
| `nc-coordinator.lua` | coordinator (started from `/home/.shrc`) |
| `nc-install.lua` | sets a disk up as worker or coordinator |
| `files.lua` | every file of the program; `nc-get` downloads exactly these, so add new files here |
| `nc-inspect.lua` | read-only check of what a worker sees |
| `nc-push.lua` | sends the program to the workers over the network (run on the coordinator) |
| `config.lua` | settings |
| `lib/nc/design.lua` | the layout grid and the designs table |
| `worker-pairing.lua`, `worker-heat.lua`, `worker-coordinator.lua` | written by a worker: its pairing, learned hull heat, and the coordinator it follows |
| `coordinator-fleet.lua` | written by the coordinator: worker order (edit to reorder reactors) and disabled reactors |
| `nc.log` | log |

`nc-get.lua` in the repository root is the downloader; it lives in `/home/bin` on the install computer and updates itself.

The `hud.lua` and `config.lua` in the repository root are the plain power display (GTNH-PowerDisplay with mirroring and net rate). They're separate from this program.

## Credits

The HUD power bar is based on [GTNH-PowerDisplay](https://github.com/DylanTaylor1/GTNH-PowerDisplay) by DylanTaylor1 (MIT). Layout and design data are from the GTNH wiki's Vacuum Reactor page.
