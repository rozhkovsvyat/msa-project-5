# Сборка внутри Docker: на машине не нужны JDK и Gradle. Тесты выполняются на этом же этапе.
# Образов openjdk на Docker Hub больше нет (openjdk:24-slim из шаблона не скачивается), поэтому Eclipse Temurin.
FROM eclipse-temurin:17-jdk AS build
WORKDIR /src
COPY gradlew settings.gradle build.gradle ./
COPY gradle gradle
RUN --mount=type=cache,target=/root/.gradle sh ./gradlew --no-daemon --quiet dependencies > /dev/null
COPY src src
RUN --mount=type=cache,target=/root/.gradle sh ./gradlew --no-daemon build

FROM eclipse-temurin:17-jre
WORKDIR /app
COPY --from=build /src/build/libs/batch-processing-*.jar app.jar
# Куча — половина лимита памяти контейнера: при 512 МиБ JVM берёт 247 МиБ (видно в первой строке лога).
# Вторая половина остаётся на метаданные классов, код JIT, стеки потоков и буферы.
ENTRYPOINT ["java", "-XX:MaxRAMPercentage=50", "-jar", "/app/app.jar"]
