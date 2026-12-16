pipeline {
    agent any

    environment {
        APP_NAME = 'my-app'
        APP_ENV  = 'production'
        // docker credential 
        DOCKERHUB_CREDENTIALS = credentials('docker-jenkins')
    }


    // define tools to be used in the pipeline
    tools {
        maven 'maven-3.9.9'
    }
    // Define the stages of the pipeline
    stages {


        stage('Checkout') {
            steps {
                git branch: 'jenkins',
                    url: 'https://github.com/Ahmed363-Essam/vprofile-multi-vms.git'
            }
        }


        stage('Build') {
            steps {
                echo "Building ${APP_NAME}..."
                sh 'mvn clean install -DskipTests'
                
            }

            post {
                success {
                    echo 'Build stage completed successfully!'
                }
                failure {
                    echo 'Build stage failed. Check the console logs.'
                }
            }
        }

        stage('Test') {
            steps {
                echo "Running tests for ${APP_NAME}..."
                sh 'mvn test'
            }

            post {
                success {
                    echo 'Test stage completed successfully!'
                }
                failure {
                    echo 'Test stage failed. Check the console logs.'
                }
            }
        }

        stage('Integration Test') {
            steps {
                 sh 'mvn verify -DskipUnitTests'
            }

            post {
                success {
                    echo 'Integration Test stage completed successfully!'
                }
                failure {
                    echo 'Integration Test stage failed. Check the console logs.'
                }
            }
        }


        stage ('CODE ANALYSIS WITH CHECKSTYLE'){
                steps {
                    sh 'mvn checkstyle:checkstyle'
                }
                post {
                    success {
                        echo 'Generated Analysis Result'
                    }
                    failure {
                        echo 'Analysis failed. Check the console logs.'
                    }
                }
            }



        // stage('SonarQube Analysis') {
        //     steps {
        //         withSonarQubeEnv('sonarqube') {
        //             sh '''
        //             mvn org.sonarsource.scanner.maven:sonar-maven-plugin:5.9.0.7382:sonar \
        //                 -Dsonar.projectKey=vprofile \
        //                 -Dsonar.projectName=vprofile \
        //                 -Dsonar.java.checkstyle.reportPaths=target/checkstyle-result.xml
        //             '''
        //         }
        //     }
        // }


        // stage('Quality Gate') {
        //     steps {
        //         timeout(time: 5, unit: 'MINUTES') {
        //             waitForQualityGate abortPipeline: true
        //         }
        //     }
        // }

            stage('Docker Build & Push') {
                steps {
                    withEnv(["PATH+DOCKER=${tool 'docker'}"]) {
                        sh '''
                        docker --version
                        # docker-jenkins is a "Secret text" credential: the token is in $DOCKERHUB_CREDENTIALS
                        echo "$DOCKERHUB_CREDENTIALS" | docker login -u "ahmedessam404" --password-stdin


                        docker build -t ahmedessam404/vprofileapp:$BUILD_NUMBER -f docker/app/Dockerfile docker/app
                        docker push ahmedessam404/vprofileapp:$BUILD_NUMBER
                        docker logout
             
                        '''
                    }
                }
            }


    }

    post {
        success {
            echo 'Pipeline completed successfully!'
        }
        failure {
            echo 'Pipeline failed. Check the console logs.'
        }
    }
}
