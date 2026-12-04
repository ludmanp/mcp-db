// Connectivity check (prints the login user and TLS cipher) using mysql2 — the same driver the MCP
// server uses. Invoked by mcp-mysql-tunnel.sh when no mysql CLI exists.
const mysql = require("mysql2/promise");

mysql
    .createConnection({
        host: process.env.MYSQL_HOST,
        port: Number(process.env.MYSQL_PORT),
        user: process.env.MYSQL_USER,
        password: process.env.MYSQL_PASS,
        database: process.env.MYSQL_DB,
        connectTimeout: 15000,
    })
    .then(async (conn) => {
        const [[who]] = await conn.query("SELECT CURRENT_USER() AS user");
        const [[tls]] = await conn.query("SHOW SESSION STATUS LIKE 'Ssl_cipher'");
        console.log(`user=${who.user} tls=${tls.Value || "none"}`);
        await conn.end();
    })
    .catch((err) => {
        console.error(err.message);
        process.exit(1);
    });
