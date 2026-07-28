import Testing
@testable import JiraCodexCore

@Suite("ADF conversion")
struct ADFConverterTests {
    @Test func convertsCommonADFNodesToMarkdown() {
        let document: [String: Any] = [
            "type": "doc",
            "content": [
                [
                    "type": "heading",
                    "attrs": ["level": 2],
                    "content": [["type": "text", "text": "Acceptance criteria"]],
                ],
                [
                    "type": "bulletList",
                    "content": [
                        [
                            "type": "listItem",
                            "content": [
                                [
                                    "type": "paragraph",
                                    "content": [
                                        [
                                            "type": "text",
                                            "text": "Keeps data",
                                            "marks": [["type": "strong"]],
                                        ],
                                    ],
                                ],
                            ],
                        ],
                        [
                            "type": "listItem",
                            "content": [
                                [
                                    "type": "paragraph",
                                    "content": [
                                        [
                                            "type": "text",
                                            "text": "API",
                                            "marks": [
                                                [
                                                    "type": "link",
                                                    "attrs": ["href": "https://example.com/api"],
                                                ],
                                            ],
                                        ],
                                    ],
                                ],
                            ],
                        ],
                    ],
                ],
                [
                    "type": "codeBlock",
                    "attrs": ["language": "swift"],
                    "content": [["type": "text", "text": "let enabled = true"]],
                ],
            ],
        ]

        let markdown = ADFConverter.markdown(from: document)

        #expect(markdown.contains("## Acceptance criteria"))
        #expect(markdown.contains("- **Keeps data**"))
        #expect(markdown.contains("- [API](https://example.com/api)"))
        #expect(markdown.contains("```swift\nlet enabled = true\n```"))
    }

    @Test func plainStringAndNilAreSafe() {
        #expect(ADFConverter.markdown(from: "plain") == "plain")
        #expect(ADFConverter.markdown(from: nil) == "")
    }
}
