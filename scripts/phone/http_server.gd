extends RefCounted
## 极简 HTTP 静态服务：只把 res://phone/index.html 送到手机浏览器。
##
## 设计上故意做得非常窄：
##   * 只认一个文件，不做目录映射 —— 杜绝路径穿越
##   * Connection: close，响应完由客户端断开
##   * 读请求头上限 8KB，超了就断开
##
## 重要：写完响应后**不能立刻 disconnect**。
## 实测 Godot 的 StreamPeerTCP 在 put_data 后立即 disconnect_from_host 会丢掉
## 尚未刷出的数据（客户端收到 0 字节）。所以这里让连接活到客户端自己关闭或超时。

const MAX_HEADER_BYTES := 8192
const PHONE_HTML := "res://phone/index.html"
const CONN_TIMEOUT_MS := 5000
const DONE_LINGER_MS := 800

## Array[Dictionary]:
##   { stream, buf: PackedByteArray, done: bool, born_ms: int, done_ms: int }
var _conns: Array = []
var _tcp: TCPServer
var _html: String = ""
var _ready := false


func listen(port: int) -> int:
	_html = _load_html()
	_tcp = TCPServer.new()
	var err := _tcp.listen(port, "0.0.0.0")   # 必须 0.0.0.0，绑 127.0.0.1 手机连不上
	if err == OK:
		_ready = true
	return err


func stop() -> void:
	for c in _conns:
		if is_instance_valid(c.stream):
			c.stream.disconnect_from_host()
	_conns.clear()
	if _tcp:
		_tcp.stop()
	_ready = false


func is_ready() -> bool:
	return _ready


func port() -> int:
	return _tcp.get_local_port() if _ready else 0


## 每帧调用。
func poll() -> void:
	if not _ready:
		return

	var now := Time.get_ticks_msec()

	while _tcp.is_connection_available():
		var s := _tcp.take_connection()
		if s == null:
			break
		_conns.append({
			"stream": s, "buf": PackedByteArray(),
			"done": false, "born_ms": now, "done_ms": 0,
		})

	var i := 0
	while i < _conns.size():
		var c: Dictionary = _conns[i]
		var s: StreamPeerTCP = c.stream
		if not is_instance_valid(s):
			_conns.remove_at(i)
			continue

		s.poll()
		var status := s.get_status()

		# 已经回完响应：等客户端断开，或 linger 到期
		if c.done:
			if status != StreamPeerTCP.STATUS_CONNECTED:
				s.disconnect_from_host()
				_conns.remove_at(i)
				continue
			if now - int(c.done_ms) > DONE_LINGER_MS:
				s.disconnect_from_host()
				_conns.remove_at(i)
				continue
			i += 1
			continue

		if status != StreamPeerTCP.STATUS_CONNECTED:
			s.disconnect_from_host()
			_conns.remove_at(i)
			continue

		var avail := s.get_available_bytes()
		if avail > 0:
			var res := s.get_partial_data(avail)
			if res[0] == OK:
				c.buf = (c.buf as PackedByteArray) + res[1]

		var header_end := _find_header_end(c.buf)
		if header_end >= 0:
			var head := (c.buf as PackedByteArray).slice(0, header_end).get_string_from_utf8()
			var lines := head.split("\r\n")
			var request_line: String = lines[0] if lines.size() > 0 else ""
			_send_response(s, request_line)
			c.done = true
			c.done_ms = now
			i += 1
			continue

		if (c.buf as PackedByteArray).size() > MAX_HEADER_BYTES:
			s.disconnect_from_host()
			_conns.remove_at(i)
			continue

		# 迟迟不发请求头
		if now - int(c.born_ms) > CONN_TIMEOUT_MS:
			s.disconnect_from_host()
			_conns.remove_at(i)
			continue

		i += 1


func _find_header_end(buf: PackedByteArray) -> int:
	var n := buf.size()
	if n < 4:
		return -1
	for k in range(0, n - 3):
		if buf[k] == 13 and buf[k + 1] == 10 and buf[k + 2] == 13 and buf[k + 3] == 10:
			return k + 4
	return -1


func _send_response(s: StreamPeerTCP, request_line: String) -> void:
	var parts := request_line.split(" ")
	if parts.size() < 2:
		_write(s, 400, "Bad Request", "text/plain; charset=utf-8", "bad request")
		return

	var method := parts[0]
	var path := parts[1]
	if path.contains("?"):
		path = path.split("?")[0]

	if method != "GET" and method != "HEAD":
		_write(s, 405, "Method Not Allowed", "text/plain; charset=utf-8", "method not allowed")
		return

	# favicon 静默掉，避免日志噪音
	if path == "/favicon.ico":
		_write(s, 204, "No Content", "text/plain; charset=utf-8", "")
		return

	# 只服务这一个页面，其余全部 404（不做任何目录映射）
	if path != "/" and path != "/index.html":
		_write(s, 404, "Not Found", "text/plain; charset=utf-8", "not found")
		return

	if _html.is_empty():
		_write(s, 500, "Internal Server Error", "text/plain; charset=utf-8",
				"phone/index.html missing (add *.html to export filters)")
		return

	_write(s, 200, "OK", "text/html; charset=utf-8", _html)


func _write(s: StreamPeerTCP, code: int, reason: String, ctype: String, body: String) -> void:
	var data := body.to_utf8_buffer()
	var header := "HTTP/1.1 %d %s\r\n" % [code, reason]
	header += "Content-Type: %s\r\n" % ctype
	header += "Content-Length: %d\r\n" % data.size()
	header += "Cache-Control: no-store\r\n"
	header += "Access-Control-Allow-Origin: *\r\n"
	header += "Connection: close\r\n"
	header += "\r\n"
	s.put_data(header.to_utf8_buffer())
	if data.size() > 0:
		s.put_data(data)


func _load_html() -> String:
	if not FileAccess.file_exists(PHONE_HTML):
		push_warning("phone/index.html 不存在，手机页面将无法加载")
		return ""
	var f := FileAccess.open(PHONE_HTML, FileAccess.READ)
	if f == null:
		return ""
	return f.get_as_text()
