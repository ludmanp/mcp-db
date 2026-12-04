// Preloaded with NODE_OPTIONS=--require by mcp-mysql-tunnel.sh when a profile sets
// MYSQL_SSL=1. @hovecapital/read-only-mysql-mcp-server builds its mysql2 connection
// config without an `ssl` option, so it cannot log in as a user created with
// REQUIRE SSL. This hook adds `ssl` to every mysql2 createConnection/createPool
// call whose config does not set one.
//
//   MYSQL_SSL=1                    enable TLS (the server certificate chain is verified
//                                  against Node's bundled root CAs)
//   MYSQL_SSL_CA=<path>            PEM file to verify against instead of the bundled CAs
//   MYSQL_SSL_VERIFY_IDENTITY=1    also check the certificate name against MYSQL_HOST;
//                                  direct mode only, a tunnel connects to 127.0.0.1
//   MYSQL_SSL_REJECT_UNAUTHORIZED=0  encrypt without verifying the chain (last resort)
'use strict';

const fs = require('fs');
const Module = require('module');

if (process.env.MYSQL_SSL === '1') {
    const ssl = {
        minVersion: 'TLSv1.2',
        rejectUnauthorized: process.env.MYSQL_SSL_REJECT_UNAUTHORIZED !== '0',
    };
    if (process.env.MYSQL_SSL_CA) {
        ssl.ca = fs.readFileSync(process.env.MYSQL_SSL_CA, 'utf8');
    }
    if (process.env.MYSQL_SSL_VERIFY_IDENTITY === '1') {
        ssl.verifyIdentity = true;
    }

    const withSsl = (fn) =>
        function (config, ...rest) {
            if (config && typeof config === 'object' && config.ssl === undefined) {
                config = { ...config, ssl };
            }
            return fn.call(this, config, ...rest);
        };

    const patched = new WeakSet();
    const originalLoad = Module._load;

    Module._load = function (request, ...args) {
        const exported = originalLoad.call(this, request, ...args);
        if ((request === 'mysql2' || request === 'mysql2/promise') && exported && !patched.has(exported)) {
            for (const name of ['createConnection', 'createPool']) {
                if (typeof exported[name] === 'function') {
                    exported[name] = withSsl(exported[name]);
                }
            }
            patched.add(exported);
        }
        return exported;
    };
}
