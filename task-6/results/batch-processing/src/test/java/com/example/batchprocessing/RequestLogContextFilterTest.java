package com.example.batchprocessing;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import java.util.HashMap;
import java.util.Map;

import jakarta.servlet.ServletException;
import org.junit.jupiter.api.Test;
import org.slf4j.MDC;

import org.springframework.mock.web.MockHttpServletRequest;
import org.springframework.mock.web.MockHttpServletResponse;

class RequestLogContextFilterTest {

	private final RequestLogContextFilter filter = new RequestLogContextFilter();

	@Test
	void pathAndMethodAreInMdcDuringRequestAndRemovedAfter() throws Exception {
		MockHttpServletRequest request = new MockHttpServletRequest("POST", "/imports");
		request.setQueryString("token=secret");
		Map<String, String> seen = new HashMap<>();

		filter.doFilter(request, new MockHttpServletResponse(), (req, res) -> seen.putAll(MDC.getCopyOfContextMap()));

		// Путь без строки запроса: в ней могут быть данные клиента.
		assertThat(seen).containsEntry("url.path", "/imports").containsEntry("http.request.method", "POST");
		assertThat(MDC.get("url.path")).isNull();
		assertThat(MDC.get("http.request.method")).isNull();
	}

	@Test
	void pathParametersAreNotInUrlPath() throws Exception {
		MockHttpServletRequest request = new MockHttpServletRequest("POST", "/imports;token=secret");
		Map<String, String> seen = new HashMap<>();

		filter.doFilter(request, new MockHttpServletResponse(), (req, res) -> seen.putAll(MDC.getCopyOfContextMap()));

		assertThat(seen).containsEntry("url.path", "/imports");
	}

	@Test
	void keysAreRemovedEvenWhenRequestFails() {
		MockHttpServletRequest request = new MockHttpServletRequest("POST", "/pubsub/push");

		assertThatThrownBy(() -> filter.doFilter(request, new MockHttpServletResponse(), (req, res) -> {
			throw new ServletException("сбой");
		})).isInstanceOf(ServletException.class);

		assertThat(MDC.get("url.path")).isNull();
		assertThat(MDC.get("http.request.method")).isNull();
	}

}
