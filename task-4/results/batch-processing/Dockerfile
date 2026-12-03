# Образов openjdk на Docker Hub больше нет (openjdk:24-slim из шаблона не скачивается) — берём Eclipse Temurin.
FROM eclipse-temurin:21-jre
WORKDIR /app
COPY build/libs/batch-processing-*.jar app.jar
ENTRYPOINT ["java", "-jar", "/app/app.jar"]
