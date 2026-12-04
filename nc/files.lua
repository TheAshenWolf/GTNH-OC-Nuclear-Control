-- Every file of the program, relative to /home/nc/. nc-get downloads exactly these.
-- When you add, rename or delete a file in the repository, change this list too
-- (the simulator test compares it with the folder).
return {
  "files.lua",
  "config.lua",
  "nc-worker.lua",
  "nc-coordinator.lua",
  "nc-install.lua",
  "nc-inspect.lua",
  "nc-push.lua",
  "lib/nc/config.lua",
  "lib/nc/design.lua",
  "lib/nc/inventory.lua",
  "lib/nc/protocol.lua",
  "lib/nc/ui.lua",
  "lib/nc/util.lua",
  "lib/nc/worker/app.lua",
  "lib/nc/worker/pairing.lua",
  "lib/nc/worker/reactor.lua",
  "lib/nc/worker/updater.lua",
  "lib/nc/coordinator/app.lua",
  "lib/nc/coordinator/balancer.lua",
  "lib/nc/coordinator/fleet.lua",
  "lib/nc/coordinator/hud.lua",
  "lib/nc/coordinator/machines.lua",
}
