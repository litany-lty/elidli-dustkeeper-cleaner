package main

import (
	"bufio"
	"encoding/json"
	"io"
	"strings"

	"dustkeeper/internal/forage"
	"dustkeeper/internal/strictjson"

	"golang.org/x/text/unicode/norm"
)

// One newline-delimited stdio session. No listener, client callback, model,
// subprocess dispatcher, configuration changes or background jobs.
type assistSession struct {
	protocol string
	ready    bool
	blocked  bool
}

type assistRPCRequest struct {
	Version string          `json:"jsonrpc"`
	ID      json.RawMessage `json:"id"`
	Method  string          `json:"method"`
	Params  map[string]any  `json:"params"`
}

type rpcObject = map[string]any

func serveAssist(in io.Reader, out io.Writer) int {
	const lineLimit = 64 << 10
	input := bufio.NewScanner(in)
	input.Buffer(make([]byte, 4096), lineLimit)
	encoder := json.NewEncoder(out)
	session := assistSession{}
	for input.Scan() {
		reply := session.message(input.Bytes())
		if reply != nil && encoder.Encode(reply) != nil {
			return 1
		}
	}
	if input.Err() != nil {
		return 1
	}
	return 0
}

func assistTool() rpcObject {
	return rpcObject{
		"name":        "assist",
		"description": "在本机智能扫描范围内只读查找并分组。只返回统计。keep 先保留，review 请用户在鲸鱼娘中核对。不能移动或删除。",
		"inputSchema": rpcObject{
			"type": "object", "additionalProperties": false,
			"properties": rpcObject{
				"scope":  rpcObject{"type": "string", "enum": forage.AssistScopes(), "default": "all", "description": "全部、可清缓存、大文件、闲置、工程、渲染、其他、模型、核实重复模型、创作目录、视频或渲染缓存。legacy 只读汇总旧运行包与旧插件，不接受 query。savings 深查同项目可共享的工作副本，仅估算可少占的空间，不接受 query。两种查重均在本机核对内容，只报告汇总。"},
				"query":  rpcObject{"type": "string", "minLength": 1, "maxLength": 96, "description": "最多 8 个本机关键词，空格分隔，全部匹配。可用食物名称，不接受路径。"},
				"budget": rpcObject{"type": "string", "default": "65s", "description": "盘点时长，如 20s，最长 2m"},
			},
		},
		"annotations": rpcObject{"readOnlyHint": true, "destructiveHint": false, "idempotentHint": true, "openWorldHint": false},
	}
}

// Accept the SDK's opaque progress token. Do not interpret arbitrary
// extension data as capabilities, additional arguments or authorization.
func assistMetadata(raw any) bool {
	meta, ok := raw.(rpcObject)
	if !ok || len(meta) > 1 {
		return false
	}
	if len(meta) == 0 {
		return true
	}
	switch meta["progressToken"].(type) {
	case string, json.Number:
		return true
	}
	return false
}

func (s *assistSession) message(line []byte) rpcObject {
	var req assistRPCRequest
	reject := func(code int, message string) rpcObject {
		return rpcObject{"jsonrpc": "2.0", "id": req.ID, "error": rpcObject{"code": code, "message": message}}
	}
	if err := strictjson.Unmarshal(line, &req, strictjson.Defaults()); err != nil {
		req.ID = nil
		if json.Valid(line) {
			return reject(-32600, "需要单个无歧义的 JSON-RPC 2.0 请求")
		}
		return reject(-32700, "无法解析本次请求")
	}
	if req.Version != "2.0" || req.Method == "" {
		req.ID = nil
		return reject(-32600, "需要单个 JSON-RPC 2.0 请求")
	}
	params := req.Params
	// Transport metadata never becomes a query or an operation.
	if meta, present := params["_meta"]; present {
		if !assistMetadata(meta) {
			if req.ID == nil {
				return nil
			}
			req.ID = nil
			return reject(-32602, "无效的请求元数据")
		}
		delete(params, "_meta")
	}
	if req.ID == nil {
		if req.Method == "notifications/initialized" && s.protocol != "" && len(params) == 0 {
			s.ready = true
		}
		return nil // notifications, including tools/call, can never run a query
	}
	// JSON-RPC correlations are client-provided integers or short strings.
	if len(req.ID) > 256 || !(req.ID[0] == '"' || req.ID[0] == '-' || req.ID[0] >= '0' && req.ID[0] <= '9') {
		req.ID = nil
		return reject(-32600, "无效的请求编号")
	}
	send := func(result rpcObject) rpcObject { return rpcObject{"jsonrpc": "2.0", "id": req.ID, "result": result} }
	badParams := func() rpcObject { return reject(-32602, "只接受只读查找工具及其声明的参数") }
	switch req.Method {
	case "initialize":
		client, _ := params["clientInfo"].(rpcObject)
		name, _ := client["name"].(string)
		title, _ := client["title"].(string)
		protocol, _ := params["protocolVersion"].(string)
		_, caps := params["capabilities"].(rpcObject)
		if s.protocol != "" || protocol == "" || name == "" || !caps || len(params) != 3 {
			return badParams()
		}
		// Client names are not authentication. Never connect to a model, and
		// decline clients that explicitly identify a disallowed integration.
		label := strings.ToLower(norm.NFKC.String(name + " " + title))
		if s.blocked || strings.Contains(label, "anthropic") || strings.Contains(label, "claude") {
			s.blocked = true
			return reject(-32602, "此客户端不在允许范围")
		}
		switch protocol {
		case "2024-11-05", "2025-03-26", "2025-06-18", "2025-11-25":
			s.protocol = protocol
		default:
			s.protocol = "2025-11-25"
		}
		return send(rpcObject{
			"protocolVersion": s.protocol,
			"capabilities":    rpcObject{"tools": rpcObject{}},
			"serverInfo":      rpcObject{"name": "dustkeeper-pet", "version": version},
		})
	case "ping":
		if len(params) != 0 {
			return badParams()
		}
		return send(rpcObject{})
	}
	if !s.ready {
		return reject(-32002, "请先完成初始化")
	}
	switch req.Method {
	case "tools/list":
		if len(params) != 0 {
			return badParams()
		}
		return send(rpcObject{"tools": []rpcObject{assistTool()}})
	case "tools/call":
		if params["name"] != "assist" {
			return badParams()
		}
		delete(params, "name")
		args := map[string]string{}
		if raw, present := params["arguments"]; present {
			obj, ok := raw.(rpcObject)
			if !ok {
				return badParams()
			}
			for k, v := range obj {
				value, ok := v.(string)
				if !ok {
					return badParams()
				}
				args[k] = value
			}
			delete(params, "arguments")
		}
		if len(params) != 0 {
			return badParams()
		}
		report, err := findAssist(args)
		if err == forage.ErrAssistInput {
			return badParams()
		}
		if err != nil {
			return send(rpcObject{"isError": true, "content": []rpcObject{{"type": "text", "text": err.Error()}}})
		}
		body, _ := json.Marshal(report)
		result := rpcObject{"content": []rpcObject{{"type": "text", "text": string(body)}}}
		if s.protocol >= "2025-06-18" {
			result["structuredContent"] = report
		}
		return send(result)
	default:
		return reject(-32601, "不支持该方法")
	}
}
