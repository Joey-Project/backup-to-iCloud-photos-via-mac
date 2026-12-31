const offlineStatus = document.querySelector("#offline-status");

function waitForActivation(registration) {
  if (registration.active?.state === "activated") {
    return Promise.resolve();
  }

  const worker = registration.installing || registration.waiting || registration.active;
  if (!worker) {
    return Promise.reject(new Error("The service worker did not start."));
  }

  return new Promise((resolve, reject) => {
    function handleStateChange() {
      if (worker.state === "activated") {
        worker.removeEventListener("statechange", handleStateChange);
        resolve();
      } else if (worker.state === "redundant") {
        worker.removeEventListener("statechange", handleStateChange);
        reject(new Error("The service worker installation did not complete."));
      }
    }

    worker.addEventListener("statechange", handleStateChange);
    handleStateChange();
  });
}

if (offlineStatus) {
  if (!("serviceWorker" in navigator)) {
    offlineStatus.textContent = "Offline support is unavailable in this browser.";
  } else if (!window.isSecureContext) {
    offlineStatus.textContent = "Serve over HTTPS or localhost to enable offline support.";
  } else {
    navigator.serviceWorker
      .register("./service-worker.js", { scope: "./" })
      .then(waitForActivation)
      .then(() => {
        offlineStatus.textContent = "Offline app shell is ready after this first visit.";
      })
      .catch((error) => {
        console.error("Could not initialize the offline app shell.", error);
        offlineStatus.textContent = "Offline support could not be initialized.";
      });
  }
}
