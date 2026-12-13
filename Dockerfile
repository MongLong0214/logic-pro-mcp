# Directory inspection only. The macOS host is required to run any tool.
FROM swift:6.2.4-noble AS build
WORKDIR /src
COPY Package.swift Package.resolved ./
COPY Sources/ Sources/
COPY Tests/LogicProMCPTests/ Tests/LogicProMCPTests/
RUN swift build --disable-automatic-resolution -c release -j 2 --product LogicProMCPListing \
    && cp .build/release/LogicProMCPListing /usr/local/bin/logic-pro-mcp-listing

FROM swift:6.2.4-noble-slim
COPY --from=build /usr/local/bin/logic-pro-mcp-listing /usr/local/bin/
USER 65532:65532
CMD ["/usr/local/bin/logic-pro-mcp-listing"]
