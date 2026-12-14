// Google Analytics 4. 측정 ID(G-로 시작)를 아래 GA_ID에 넣으면 모든 페이지에서 통계가 켜집니다.
// 비워 두면 아무것도 불러오지 않아요.
(function () {
  var GA_ID = 'G-X4J0WK672L';
  window.track = function () {};
  if (!GA_ID || /^(localhost|127\.0\.0\.1)$/.test(location.hostname)) return;
  window.dataLayer = window.dataLayer || [];
  function gtag() { window.dataLayer.push(arguments); }
  window.gtag = gtag;
  gtag('js', new Date());
  gtag('config', GA_ID);
  // 사이트 안에서 이벤트 기록: track('affiliate_click', { shop: 'coupang' })
  window.track = function (name, params) { try { gtag('event', name, params || {}); } catch (e) {} };
  var s = document.createElement('script');
  s.async = true;
  s.src = 'https://www.googletagmanager.com/gtag/js?id=' + GA_ID;
  document.head.appendChild(s);
})();
