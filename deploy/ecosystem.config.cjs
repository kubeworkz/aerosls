// PM2 process definition for the live 4-node AeroSLS cluster.
//
// The server's disk images are sparse (the four existing node images use
// about 96 MiB on disk), but run-cluster.sh's capacity check charges each
// node a pessimistic 10 GiB. On the production host that check rejects
// `--nodes 4` before QEMU starts, so the deploy app passes --force.
//
// deploy/deploy.sh starts or restarts this config, so a fresh server or a
// reset pm2 process list gets the same arguments as the live service.
const path = require("path");

module.exports = {
  apps: [
    {
      name: "run-cluster",
      script: "/usr/bin/bash",
      args: ["-c", "./run-cluster.sh --nodes 4 --force"],
      cwd: path.resolve(__dirname, ".."),
      interpreter: "none",
      autorestart: true,
    },
  ],
};
