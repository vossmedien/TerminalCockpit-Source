import Foundation

/// Displays selected native system/init metadata; never reconstructs discovery or tool policy.
enum ClaudeAPIConsoleInitialization {
    static let source = #"""
    def init_text(value):
        if not isinstance(value, str): return ''
        value = re.sub(r'\x1b\[[0-?]*[ -/]*[@-~]', '', value)
        value = re.sub(r'[\x00-\x1f\x7f-\x9f]', ' ', value)
        value = re.sub(r'sk-ant-[A-Za-z0-9_-]+', '[API-Schlüssel verborgen]', value)
        value = re.sub(r'(?i)\bBearer\s+[^\s,;]+', 'Bearer [verborgen]', value)
        value = re.sub(r'(?i)("(?:api[_-]?key|token|secret|password|authorization)"\s*:\s*)"(?:\\.|[^"\\])*"',
                       r'\1"[verborgen]"', value)
        value = re.sub(r'(?i)((?:api[_-]?key|token|secret|password|authorization)\s*[=:]\s*)[^\s,;]+',
                       r'\1[verborgen]', value)
        value = re.sub(r'(https?://)[^/\s@]+@', r'\1[verborgen]@', value)
        value = re.sub(r'(https?://[^\s?#]+)[?#][^\s]*', r'\1[verborgen]', value)
        return value
    def init_names(event, field, label, objects=False):
        values = event.get(field)
        if not isinstance(values, list):
            display(label + ': nicht von der CLI gemeldet'); return
        names = [init_text(value.get('name') if isinstance(value, dict) and objects else value)
                 for value in values]
        display(label + ': ' + (', '.join(name for name in names if name) or 'keine'))
    def show_native_initialization(event):
        display('Native Claude-API-Initialisierung')
        init_names(event, 'tools', 'Geladene Tools')
        init_names(event, 'skills', 'Skills')
        init_names(event, 'slash_commands', 'Native Befehle')
        init_names(event, 'plugins', 'Geladene Plugins', objects=True)
        servers = event.get('mcp_servers')
        if isinstance(servers, list):
            if not servers: display('MCP: keine')
            for server in servers:
                if isinstance(server, dict):
                    display('MCP: ' + init_text(server.get('name')) + ' · '
                            + (init_text(server.get('status')) or 'Status nicht gemeldet'))
        else: display('MCP: nicht von der CLI gemeldet')
        for field, label, name in (('plugin_errors', 'Plugin-Ladefehler', 'plugin'),
                                   ('mcp_server_errors', 'MCP-Ladefehler', 'name')):
            failures = event.get(field)
            if not isinstance(failures, list): continue
            for failure in failures:
                if not isinstance(failure, dict): continue
                display(label + ': ' + (init_text(failure.get(name)) or 'ohne Namen') + ' · '
                        + (init_text(failure.get('type')) or 'unbekannter Typ') + ' · '
                        + (init_text(failure.get('message')) or 'Details nicht gemeldet'))
    """#
}
