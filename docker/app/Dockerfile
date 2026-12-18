# vprofile app image: Tomcat + the WAR that Jenkins (or you) built with Maven.
#
# Build from the REPO ROOT, after "mvn install" has created target/vprofile-v2.war:
#   docker build -t ahmedessam404/vprofileapp:<tag> -f docker/app/Dockerfile .
#
# The image does not run Maven or clone git: it packages exactly the WAR that the
# pipeline already built, tested and scanned with SonarQube.
FROM tomcat:10-jdk21

# create a dedicated non-root user for Tomcat
RUN groupadd --system --gid 1001 tomcat && \
    useradd --system --uid 1001 --gid tomcat --no-create-home --shell /usr/sbin/nologin tomcat

# remove default apps; our WAR becomes the root app (http://host:8080/)
RUN rm -rf /usr/local/tomcat/webapps/*
COPY --chown=tomcat:tomcat target/vprofile-v2.war /usr/local/tomcat/webapps/ROOT.war

# Prometheus JMX exporter java agent: JVM + Tomcat metrics on port 9404 (/metrics).
# Download from the official GitHub release, then verify the published SHA-256.
# The files stay owned by root and read-only, so the app user can't change them.
ARG JMX_EXPORTER_VERSION=1.7.0
ARG JMX_EXPORTER_SHA256=0ad843261c567d1924a017d542e14c40f2afff523d940c25ee000742fde4b3a9
ADD https://github.com/prometheus/jmx_exporter/releases/download/${JMX_EXPORTER_VERSION}/jmx_prometheus_javaagent-${JMX_EXPORTER_VERSION}.jar \
    /opt/jmx-exporter/jmx_prometheus_javaagent.jar
COPY docker/app/jmx-exporter.yaml /opt/jmx-exporter/config.yaml
RUN echo "${JMX_EXPORTER_SHA256}  /opt/jmx-exporter/jmx_prometheus_javaagent.jar" | sha256sum -c - && \
    chmod 755 /opt/jmx-exporter && chmod 644 /opt/jmx-exporter/*

# starts the JMX exporter agent, sets the heap size, and enables
# password-protected JMX for Zabbix monitoring (see setenv.sh)
COPY docker/app/setenv.sh /usr/local/tomcat/bin/setenv.sh

# Tomcat must be able to write logs, temp files, work dir and unpack the WAR
RUN chown -R tomcat:tomcat /usr/local/tomcat

# run as non-root
USER tomcat

# 8080 = the app, 9404 = Prometheus metrics (JMX exporter)
EXPOSE 8080 9404
CMD ["catalina.sh", "run"]
