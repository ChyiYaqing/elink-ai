FROM rust:1.99-slim-bookworm AS build
WORKDIR /src
COPY Cargo.toml Cargo.lock ./
COPY src/ src/
RUN cargo build --release --locked -j 1

FROM debian:bookworm-slim
COPY --from=build /src/target/release/elink-cloud /usr/local/bin/elink-cloud
USER 1000:1000
ENTRYPOINT ["/usr/local/bin/elink-cloud"]
