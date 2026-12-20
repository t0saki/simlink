// mock-gateway 实际返回的 JSON（2026-12-20 用 curl 抓的），作为解码样本。

enum Fixtures {
    static let config = #"""
    {"sim": {"number": "+8613700001111", "operator": "中国移动"}, "sip": {"host": "sip.example.com", "port": 12840, "transport": "tls", "domain": "sip.example.com", "username": "ios-3c04d30a143a", "password": "mock-sip-password", "srtp": "sdes", "codecs": ["opus", "PCMA", "PCMU"], "register_expires": 120}, "limits": {"sms_max_chars": 1000}, "features": {"stream": true, "delivery_report": false}}
    """#

    static let status = #"""
    {"modem": {"online": true, "operator": "CHINA MOBILE", "rat": "LTE", "signal_bars": 4, "ims_registered": true, "in_call": false}, "sms_storage": {"used": 2, "total": 50}, "server_ts": 1797741291749, "version": "mock-0.1"}
    """#

    static let pair = #"""
    {"device_id": "d_3c04d30a143a", "token": "2jWo0-0IoDmRBzrR58vsnxP59nA4mWmu9LMGlA-uCWg", "push_key": "Exxpwtc6RLMFMfsR7DVuU6Z0rqpou9lNpdhCtAWiLp8="}
    """#

    static let sentMessage = #"""
    {"id": "m_ba21ee3378906677", "peer": "10086", "direction": "out", "body": "CXYE", "ts": 1797741307982, "status": "queued", "error": null, "read": true, "client_id": "c-1"}
    """#

    static let liveCall = #"""
    {"id": "aaaaaaaa-1111-2222-3333-444444444444", "peer": "+8613800138000", "direction": "out", "start_ts": 1797741309242, "answer_ts": null, "end_ts": null, "result": null, "seen": true}
    """#

    static let endedCall = #"""
    {"id": "c26eaee3-2404-4c2c-be39-a44bc0f511a8", "peer": "+8613800138000", "direction": "in", "start_ts": 1797741308023, "answer_ts": 1797741309099, "end_ts": 1797741309132, "result": "answered", "seen": false}
    """#

    /// 每种事件类型各一条，外加一条不认识的类型和一条 data 坏掉的。
    static let syncPage = #"""
    {"events": [
      {"seq": 1, "type": "message.upsert", "data": {"id": "m_d51577ce60c6d66a", "peer": "+8613800138000", "direction": "in", "body": "到新加坡那边还习惯吗？", "ts": 1797222890879, "status": "received", "error": null, "read": true, "client_id": null}},
      {"seq": 16, "type": "call.upsert", "data": {"id": "2f943cf0-b4da-4201-b195-4c58feb63d55", "peer": "+8613800138000", "direction": "in", "start_ts": 1797309290879, "answer_ts": 1797309298879, "end_ts": 1797310052879, "result": "answered", "seen": true}},
      {"seq": 24, "type": "thread.delete", "data": {"peer": "+8613912345678", "up_to_ts": 1797741307982}},
      {"seq": 25, "type": "thread.read", "data": {"peer": "95588", "up_to_ts": 9999999999999}},
      {"seq": 26, "type": "message.delete", "data": {"id": "m_nope"}},
      {"seq": 27, "type": "contact.upsert", "data": {"name": "x"}},
      {"seq": 28, "type": "message.upsert", "data": {"id": "m_broken"}}
    ], "next": "5f3a9c1e:28", "has_more": true}
    """#
}
