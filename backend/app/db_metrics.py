"""Per-request PostgreSQL result volume for the application's own logs."""
import json
import logging
from contextvars import ContextVar
from dataclasses import dataclass

logger = logging.getLogger('uvicorn.error')


@dataclass
class DatabaseMetrics:
    transactions: int = 0
    queries: int = 0
    result_rows: int = 0
    result_bytes: int = 0
    mcp_tool: str | None = None

    def add_result(self, result):
        # DataRow framing is one message byte, a four-byte message length, a
        # two-byte field count, and four length bytes per field (including NULL).
        rows, columns = result.ntuples, result.nfields
        self.result_rows += rows
        self.result_bytes += rows * (7 + 4 * columns)
        for row in range(rows):
            for column in range(columns):
                self.result_bytes += len(result.get_value(row, column) or b'')


active_db_metrics = ContextVar('active_db_metrics', default=None)


class DatabaseMetricsMiddleware:
    def __init__(self, app):
        self.app = app

    async def __call__(self, scope, receive, send):
        if scope['type'] != 'http':
            await self.app(scope, receive, send)
            return

        metrics = DatabaseMetrics()
        token = active_db_metrics.set(metrics)
        status = 500

        async def capture_status(message):
            nonlocal status
            if message['type'] == 'http.response.start':
                status = message['status']
            await send(message)

        try:
            await self.app(scope, receive, capture_status)
        finally:
            active_db_metrics.reset(token)
            if metrics.transactions:
                route = getattr(scope.get('route'), 'path', None)
                if not route and scope['path'] == '/mcp':
                    route = '/mcp'
                logger.info('db_usage %s', json.dumps(dict(
                    route=route or 'unmatched', status=status, **vars(metrics),
                ), separators=(',', ':')))
