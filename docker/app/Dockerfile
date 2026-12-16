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

# enables password-protected JMX for Zabbix monitoring (see setenv.sh)
COPY docker/app/setenv.sh /usr/local/tomcat/bin/setenv.sh

# Tomcat must be able to write logs, temp files, work dir and unpack the WAR
RUN chown -R tomcat:tomcat /usr/local/tomcat

# run as non-root
USER tomcat

EXPOSE 8080
CMD ["catalina.sh", "run"]
