# BetterWright packaged from the npm registry rather than installed into the
# agent's home with `bun add -g`.
#
# Why this file exists at all: the gateway's MCP config runs betterwright, so it
# has to be on the system PATH with a version we pin. A global `bun add -g` put
# it in /home/agent/.bun, outside the flake, invisible to `nixos-rebuild` and
# gone after a home wipe.
#
# Two details worth knowing:
#   * Upstream only publishes `engines.bun`, but every code path we use (CLI,
#     worker, MCP server) also runs on Node 22+. So we package it with node and
#     skip bun entirely rather than pulling a second JS runtime into the closure.
#   * The dist/ directory ships prebuilt in the tarball, so there is no build
#     step (dontNpmBuild). The browser is not bundled either: the managed
#     BetterChromium is a generic-linux ELF NixOS can't exec, so the host points
#     betterwright at nixpkgs `chromium` via `betterwright configure`.
{ lib
, buildNpmPackage
, fetchurl
, nodejs
}:

buildNpmPackage rec {
  pname = "betterwright";
  version = "2.10.0";

  src = fetchurl {
    url = "https://registry.npmjs.org/betterwright/-/${pname}-${version}.tgz";
    hash = "sha256-Wh/PKDyPmuZQ+uo8ZPVBazMa3Icl2W4QN1Bx/KDCbrQ=";
  };

  # Two things the published tarball doesn't give us, fixed up here:
  #
  # 1. No lockfile — buildNpmPackage refuses to resolve deps without one (that
  #    is what keeps npmDepsHash meaningful), and without a lock the tree would
  #    drift on every npm-side release. Generated once from the published
  #    2.10.0 tarball with `npm install --package-lock-only --ignore-scripts`;
  #    regenerate it when bumping `version`, or the hashes disagree.
  # 2. `betterwright mcp` needs @modelcontextprotocol/sdk at runtime, but
  #    upstream lists it as a *dev* dependency plus an optional peer, so a
  #    production install prunes it away and the server refuses to start. Move
  #    it into real dependencies before npm ci runs.
  postPatch = ''
    cp ${./package-lock.json} package-lock.json
    ${nodejs}/bin/node -e '
      const fs = require("fs");
      const pkg = JSON.parse(fs.readFileSync("package.json", "utf8"));
      pkg.dependencies["@modelcontextprotocol/sdk"] = "1.32.3";
      delete pkg.devDependencies["@modelcontextprotocol/sdk"];
      fs.writeFileSync("package.json", JSON.stringify(pkg, null, 2) + "\n");
    '
  '';

  npmDepsHash = "sha256-pLhCCbN+g2HrHudUWqWIpJXuq9An1TkVj9HQpBToojk=";

  # dist/ is committed in the published tarball; no bundler or tsc in the sandbox.
  dontNpmBuild = true;

  meta = {
    description = "Persistent, policy-guarded Playwright browser for AI agents";
    homepage = "https://github.com/BetterWright/betterwright";
    license = lib.licenses.mit;
    mainProgram = "betterwright";
  };
}
