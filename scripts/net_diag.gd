extends RefCounted
## 局域网可达性自检与防火墙辅助。
##
## 背景（实测）：
##   * Windows 在「公用网络(Public)」配置下默认阻止全部入站连接，
##     手机连 8080 会直接被丢包 —— 表现就是"扫码没反应 / 打不开"。
##   * 首次监听端口时系统会弹窗询问；若当时点了取消，规则就不存在，
##     之后不会再弹，端口从此被静默拦截。
##
## 本模块做两件事：
##   1. 诊断：判断当前网络类型、端口是否可能被拦
##   2. 辅助：尝试用 netsh 自动放行（需要管理员权限，失败则给出可复制的命令）

## 诊断结果的严重级别
enum Level { OK, WARN, ERROR }

## 返回 { level, title, detail, fix_command }
## fix_command 是给用户复制到管理员 PowerShell 的命令（没有则为空）
static func diagnose(ports: Array) -> Dictionary:
	var port_str := ",".join(ports.map(func(p): return str(p)))

	var public_ifaces: Array = []
	var private_ifaces: Array = []
	for p in _connection_profiles():
		if p.category == "Public":
			public_ifaces.append(p.alias)
		else:
			private_ifaces.append(p.alias)

	if not public_ifaces.is_empty():
		return {
			"level": Level.ERROR,
			"title": "网络处于「公用」，入站连接被系统拦截",
			"detail": "网卡：%s\nWindows 在公用网络下默认阻止所有入站连接，手机连不上。\n需要把网络改为「专用」。"
					% ", ".join(public_ifaces),
			"fix_command": "Set-NetConnectionProfile -InterfaceAlias \"%s\" -NetworkCategory Private\n"
					% public_ifaces[0]
					+ "New-NetFirewallRule -DisplayName \"LAN Tank\" -Direction Inbound -Profile Any -Protocol TCP -LocalPort %s -Action Allow"
					% port_str,
		}

	if private_ifaces.is_empty():
		return {
			"level": Level.ERROR,
			"title": "没有找到可用的网络连接",
			"detail": "请确认网线/WiFi 已连接，且手机与电脑在同一局域网。",
			"fix_command": "",
		}

	return {
		"level": Level.WARN,
		"title": "网络是「专用」，但防火墙规则需确认",
		"detail": "如果手机仍打不开，请在管理员 PowerShell 里放行端口。",
		"fix_command": "New-NetFirewallRule -DisplayName \"LAN Tank\" -Direction Inbound -Profile Any -Protocol TCP -LocalPort %s -Action Allow"
				% port_str,
	}


## 尝试自动放行端口（需要管理员权限）。返回是否成功。
## 用 netsh 而不是 PowerShell cmdlet，因为 netsh 在某些环境下更可用。
static func try_open_firewall(ports: Array) -> bool:
	var port_str := ",".join(ports.map(func(p): return str(p)))
	var args := [
		"advfirewall", "firewall", "add", "rule",
		"name=LAN Tank",
		"dir=in",
		"action=allow",
		"protocol=TCP",
		"localport=" + port_str,
		"profile=any",
	]
	var out := []
	var code := OS.execute("netsh", args, out, true)
	# netsh 在已存在同名规则时会返回非 0，视为"已放行"也可以接受
	if code == 0:
		return true
	for line in out:
		if str(line).contains("已存在") or str(line).to_lower().contains("exists"):
			return true
	return false


## 尝试把网络切到「专用」。需要管理员权限。
static func try_set_private(alias: String) -> bool:
	var out := []
	var code := OS.execute("powershell", [
		"-NoProfile", "-Command",
		"Set-NetConnectionProfile -InterfaceAlias '%s' -NetworkCategory Private" % alias,
	], out, true)
	return code == 0


# ---------------------------------------------------------------------------

## 读当前连接配置。用 ipconfig/route 之外的轻量方式：
## 通过 PowerShell 读一次，避免依赖 .NET 的 Windows 网络 API。
static func _connection_profiles() -> Array:
	var out := []
	var lines := []
	var code := OS.execute("powershell", [
		"-NoProfile", "-Command",
		"Get-NetConnectionProfile | ForEach-Object { $_.InterfaceAlias + '|' + $_.NetworkCategory }",
	], lines, true)
	if code != 0:
		return out
	for raw in lines:
		var line := str(raw).strip_edges()
		if line.is_empty() or not line.contains("|"):
			continue
		var parts := line.split("|")
		if parts.size() < 2:
			continue
		out.append({"alias": parts[0].strip_edges(), "category": parts[1].strip_edges()})
	return out
