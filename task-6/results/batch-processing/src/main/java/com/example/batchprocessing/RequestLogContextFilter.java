package com.example.batchprocessing;

import java.io.IOException;

import jakarta.servlet.FilterChain;
import jakarta.servlet.ServletException;
import jakarta.servlet.http.HttpServletRequest;
import jakarta.servlet.http.HttpServletResponse;

import org.slf4j.MDC;

import org.springframework.boot.autoconfigure.condition.ConditionalOnProperty;
import org.springframework.stereotype.Component;
import org.springframework.web.filter.OncePerRequestFilter;
import org.springframework.web.util.UrlPathHelper;

/**
 * Кладёт в MDC путь и метод HTTP-запроса, пока он обрабатывается. Логи в формате ECS выводят их полями url.path
 * и http.request.method в каждой строке запроса, в том числе в строках задания и шагов: задание идёт в потоке запроса.
 * trace.id и span.id в MDC кладёт Micrometer Tracing. Путь берётся без строки запроса и без параметров пути после «;»
 * (UrlPathHelper.getPathWithinApplication): в них могут быть данные клиента, например {@code /imports;token=...}.
 * После запроса ключи удаляются, иначе поток Tomcat унёс бы их в чужой запрос.
 */
@Component
@ConditionalOnProperty(name = "product-import.mode", havingValue = "service", matchIfMissing = true)
public class RequestLogContextFilter extends OncePerRequestFilter {

	static final String URL_PATH = "url.path";

	static final String HTTP_METHOD = "http.request.method";

	@Override
	protected void doFilterInternal(HttpServletRequest request, HttpServletResponse response, FilterChain chain)
			throws ServletException, IOException {
		MDC.put(URL_PATH, UrlPathHelper.defaultInstance.getPathWithinApplication(request));
		MDC.put(HTTP_METHOD, request.getMethod());
		try {
			chain.doFilter(request, response);
		}
		finally {
			MDC.remove(URL_PATH);
			MDC.remove(HTTP_METHOD);
		}
	}

}
