// CI/CD: GitHub -> Jenkins -> docker build -> Docker Hub -> blue-green deploy on EC2 -> health check
// Jenkins runs on the same EC2 host as the app; the `jenkins` user is in the `docker` group.

pipeline {
  agent any

  parameters {
    booleanParam(
      name: 'SIMULATE_FAILED_HEALTHCHECK',
      defaultValue: false,
      description: 'Demo only: make the post-deploy health check fail, to show the automatic rollback'
    )
  }

  environment {
    // CHANGE THIS to your Docker Hub repository (a public name, not a secret)
    IMAGE_REPO     = 'devsivaops/kanban-dashboard'
    // ID of a "Username with password" credential: Docker Hub username + access token
    REGISTRY_CREDS = 'dockerhub-creds'
    DEPLOY         = './deploy/bluegreen.sh'
  }

  options {
    timestamps()
    disableConcurrentBuilds()          // never run two deploys at the same time
    buildDiscarder(logRotator(numToKeepStr: '30'))
    timeout(time: 30, unit: 'MINUTES')
  }

  triggers {
    githubPush()                       // fired by the GitHub webhook
  }

  stages {
    stage('Checkout') {
      steps {
        checkout scm
        script {
          env.GIT_SHA   = sh(script: 'git rev-parse --short=7 HEAD', returnStdout: true).trim()
          env.IMAGE_TAG = "${env.BUILD_NUMBER}-${env.GIT_SHA}"     // e.g. 14-3f2a9c1
          currentBuild.description = env.IMAGE_TAG
        }
        echo "Will build ${env.IMAGE_REPO}:${env.IMAGE_TAG}"
      }
    }

    stage('Build image') {
      steps {
        sh '''
          docker build --pull \
            --build-arg APP_VERSION="$IMAGE_TAG" \
            -t "$IMAGE_REPO:$IMAGE_TAG" \
            -t "$IMAGE_REPO:latest" .
        '''
      }
    }

    stage('Test image') {
      steps {
        sh '''
          set -e
          user=$(docker inspect -f '{{.Config.User}}' "$IMAGE_REPO:$IMAGE_TAG")
          echo "image user: $user"
          if [ -z "$user" ] || [ "$user" = root ] || [ "$user" = 0 ]; then
            echo "Image would run as root - refusing to ship it"; exit 1
          fi

          cid=$(docker run -d --read-only --tmpfs /tmp "$IMAGE_REPO:$IMAGE_TAG")
          trap 'docker rm -f "$cid" >/dev/null' EXIT
          s=starting
          for i in $(seq 1 30); do
            s=$(docker inspect -f '{{.State.Health.Status}}' "$cid")
            [ "$s" = healthy ] || [ "$s" = unhealthy ] && break
            sleep 2
          done
          echo "pre-push smoke test: $s"
          [ "$s" = healthy ]
        '''
      }
    }

    stage('Push to registry') {
      steps {
        withCredentials([usernamePassword(credentialsId: env.REGISTRY_CREDS,
                                          usernameVariable: 'REG_USER',
                                          passwordVariable: 'REG_TOKEN')]) {
          // single quotes: the shell expands the secret, Groovy never sees it, Jenkins masks it in the log
          sh '''
            echo "$REG_TOKEN" | docker login -u "$REG_USER" --password-stdin
            docker push "$IMAGE_REPO:$IMAGE_TAG"
            docker push "$IMAGE_REPO:latest"
          '''
        }
      }
      post {
        always { sh 'docker logout >/dev/null 2>&1 || true' }
      }
    }

    stage('Deploy (blue-green)') {
      steps {
        // pulls the pushed tag from the registry, starts it next to the live
        // container, waits for HEALTHCHECK, then switches the proxy to it
        sh 'chmod +x "$DEPLOY" && "$DEPLOY" deploy "$IMAGE_REPO" "$IMAGE_TAG"'
      }
    }

    stage('Health check') {
      steps {
        script {
          def expected = params.SIMULATE_FAILED_HEALTHCHECK ? 'simulated-wrong-version' : env.IMAGE_TAG
          // docker ps state + HEALTHCHECK status + curl the public endpoint for the expected version
          sh "\"\$DEPLOY\" verify '${expected}'"
        }
      }
    }

    stage('Finalize') {
      steps {
        sh '"$DEPLOY" finalize'        // only now is the old container removed
      }
    }
  }

  post {
    success {
      echo "SUCCESS: ${env.IMAGE_REPO}:${env.IMAGE_TAG} is live"
    }
    failure {
      echo 'FAILED: rolling back to the previous container (if traffic had already been switched)'
      sh '"$DEPLOY" rollback || true'
    }
    always {
      sh '"$DEPLOY" status || true'
      sh 'docker image prune -f >/dev/null 2>&1 || true'
    }
  }
}
