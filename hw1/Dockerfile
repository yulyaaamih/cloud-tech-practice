FROM gradle:8.14-jdk17 AS build
WORKDIR /app
COPY . .
RUN gradle --no-daemon -Pvaadin.productionMode=true bootJar

FROM eclipse-temurin:17.0.18_8-jdk
WORKDIR /app
COPY --from=build /app/build/libs/spring-petclinic-4.0.0-SNAPSHOT.jar petclinic.jar
ENTRYPOINT ["java", "-jar", "petclinic.jar"]
