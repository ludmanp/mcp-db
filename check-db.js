// SELECT 1 connectivity check using mysql2 — the same driver the MCP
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
        await conn.query("SELECT 1");
        await conn.end();
    })
    .catch((err) => {
        console.error(err.message);
        process.exit(1);
    });
