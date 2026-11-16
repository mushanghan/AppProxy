import CYaml
import Foundation

/// LibYAML's event parser does not construct/expand an object graph.
/// Bound structural complexity BEFORE Yams composes recursive Node values.
enum YAMLPreflight {
  static func validate(_ data: Data) throws {
    try data.withUnsafeBytes { bytes in
      var parser = yaml_parser_t()
      guard yaml_parser_initialize(&parser) != 0 else { throw AppProxyError("无法初始化 YAML 解析器。") }
      defer { yaml_parser_delete(&parser) }
      yaml_parser_set_input_string(
        &parser, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count)
      var depth = 0
      var count = 0
      var documents = 0
      while true {
        var event = yaml_event_t()
        guard yaml_parser_parse(&parser, &event) != 0 else {
          throw AppProxyError("YAML 语法无效；原文不显示。")
        }
        defer { yaml_event_delete(&event) }
        count += 1
        guard count <= 50000 else { throw AppProxyError("YAML 事件数量超限。") }
        switch event.type {
        case YAML_STREAM_END_EVENT: return
        case YAML_DOCUMENT_START_EVENT:
          documents += 1
          guard documents == 1 else { throw AppProxyError("订阅只能包含一个 YAML 文档。") }
        case YAML_ALIAS_EVENT: throw AppProxyError("不接受 YAML 别名。")
        case YAML_SCALAR_EVENT:
          guard event.data.scalar.anchor == nil, event.data.scalar.tag == nil,
            event.data.scalar.length <= 16384
          else { throw AppProxyError("不接受 YAML 锚点、自定义标签或超长字段。") }
        case YAML_MAPPING_START_EVENT:
          guard event.data.mapping_start.anchor == nil, event.data.mapping_start.tag == nil else {
            throw AppProxyError("不接受 YAML 锚点或标签。")
          }
          depth += 1
        case YAML_SEQUENCE_START_EVENT:
          guard event.data.sequence_start.anchor == nil, event.data.sequence_start.tag == nil else {
            throw AppProxyError("不接受 YAML 锚点或标签。")
          }
          depth += 1
        case YAML_MAPPING_END_EVENT, YAML_SEQUENCE_END_EVENT: depth -= 1
        default: break
        }
        guard depth <= 16 else { throw AppProxyError("YAML 层级超过安全限制。") }
      }
    }
  }
}
